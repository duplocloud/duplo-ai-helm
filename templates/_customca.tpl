{{/*
Custom CA bundle (global.customCA).

Enterprises terminate TLS with an internal PKI or re-sign egress through an inspecting proxy, so
workloads that call out over TLS must also trust that CA. REQUESTS_CA_BUNDLE (requests/certifi),
CURL_CA_BUNDLE and GIT_SSL_CAINFO REPLACE the default trust store rather than adding to it, and
SSL_CERT_FILE replaces OpenSSL's default bundle file, so pointing them at the custom CA alone breaks
calls to public endpoints (LLM provider, IdP, GitHub). Instead a small init container concatenates
the init image's system bundle and the custom CA into an emptyDir, and every TLS-related variable
points at that combined file. NODE_EXTRA_CA_CERTS appends to Node's built-in roots either way.

Every helper takes (dict "root" $ "component" "<values key>"), e.g. "backend" or "helpdeskMcp".
*/}}

{{/* "true" when the CA bundle applies to this component, "" otherwise. */}}
{{- define "duplo-ai-helpdesk.customCA.enabled" -}}
{{- $ca := (.root.Values.global).customCA | default dict -}}
{{- if and $ca.enabled (not (has .component ($ca.excludeComponents | default list))) -}}true{{- end -}}
{{- end -}}

{{- define "duplo-ai-helpdesk.customCA.configMapName" -}}
{{- printf "%s-custom-ca" (include "duplo-ai-helpdesk.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "duplo-ai-helpdesk.customCA.bundlePath" -}}
{{- printf "%s/ca-bundle.crt" (trimSuffix "/" .root.Values.global.customCA.bundleMountPath) -}}
{{- end -}}

{{/* Fails the render unless exactly one CA source is set. Called from templates/custom-ca-configmap.yaml. */}}
{{- define "duplo-ai-helpdesk.customCA.validate" -}}
{{- $ca := (.Values.global).customCA | default dict -}}
{{- if $ca.enabled -}}
{{- $sources := 0 -}}
{{- if $ca.existingConfigMap }}{{ $sources = add1 $sources }}{{ end -}}
{{- if $ca.existingSecret }}{{ $sources = add1 $sources }}{{ end -}}
{{- if $ca.pem }}{{ $sources = add1 $sources }}{{ end -}}
{{- if ne (int $sources) 1 -}}
{{- fail "global.customCA.enabled=true needs exactly one of global.customCA.existingConfigMap, global.customCA.existingSecret or global.customCA.pem" -}}
{{- end -}}
{{- if not $ca.key -}}
{{- fail "global.customCA.key must name the key that holds the PEM certificate(s)" -}}
{{- end -}}
{{- if and $ca.pem (not (contains "BEGIN CERTIFICATE" $ca.pem)) -}}
{{- fail "global.customCA.pem must contain one or more PEM certificates (-----BEGIN CERTIFICATE-----)" -}}
{{- end -}}
{{- $known := list "backend" "duploAgent" "helpdeskMcp" "coreMcp" "collector" "slackBackend" "teamsBackend" -}}
{{- range ($ca.excludeComponents | default list) -}}
{{- if not (has . $known) -}}
{{- fail (printf "global.customCA.excludeComponents has unknown component %q; use the values key, one of: %s" (toString .) (join ", " $known)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Pod annotation that rolls the pods when an inline global.customCA.pem changes. */}}
{{- define "duplo-ai-helpdesk.customCA.podAnnotations" -}}
{{- with .root.Values.global.customCA.pem -}}
checksum/custom-ca: {{ . | sha256sum }}
{{- end -}}
{{- end -}}

{{/* The init container (a list item) that builds <bundleMountPath>/ca-bundle.crt. */}}
{{- define "duplo-ai-helpdesk.customCA.initContainer" -}}
{{- $ca := .root.Values.global.customCA -}}
- name: custom-ca-bundle
  {{- /* The chart's own busybox helper image (quay.io mirror, digest-pinnable): no extra image to mirror for
         air-gapped installs, and its CA bundle tracks the Debian release rather than a frozen Alpine one. */}}
  image: {{ include "duplo-ai-helpdesk.imageRef" .root.Values.busyboxImage | quote }}
  imagePullPolicy: {{ .root.Values.busyboxImage.pullPolicy }}
  {{- with $ca.securityContext }}
  securityContext:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  command:
    - sh
    - -c
    - |
      set -eu
      system=""
      for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
        if [ -s "$f" ]; then system="$f"; break; fi
      done
      if [ -z "$system" ]; then
        echo "custom-ca-bundle: no system CA bundle found in image {{ include "duplo-ai-helpdesk.imageRef" .root.Values.busyboxImage }}" >&2
        exit 1
      fi
      if ! grep -q "BEGIN CERTIFICATE" /custom-ca-source/ca.crt; then
        echo "custom-ca-bundle: key {{ $ca.key }} holds no PEM certificate" >&2
        exit 1
      fi
      { cat "$system"; echo; cat /custom-ca-source/ca.crt; echo; } > /custom-ca-bundle/ca-bundle.crt
      echo "custom-ca-bundle: $(grep -c "BEGIN CERTIFICATE" /custom-ca-bundle/ca-bundle.crt) certificates ($system + {{ $ca.key }})"
  {{- with $ca.resources }}
  resources:
    {{- toYaml . | nindent 4 }}
  {{- end }}
  volumeMounts:
    - name: custom-ca-source
      mountPath: /custom-ca-source
      readOnly: true
    - name: custom-ca-bundle
      mountPath: /custom-ca-bundle
{{- end -}}

{{/* Volumes (list items): the CA source and the emptyDir the combined bundle is written to. */}}
{{- define "duplo-ai-helpdesk.customCA.volumes" -}}
{{- $ca := .root.Values.global.customCA -}}
- name: custom-ca-source
  {{- if $ca.existingSecret }}
  secret:
    secretName: {{ $ca.existingSecret }}
    items:
      - key: {{ $ca.key }}
        path: ca.crt
  {{- else }}
  configMap:
    name: {{ $ca.existingConfigMap | default (include "duplo-ai-helpdesk.customCA.configMapName" .root) }}
    items:
      - key: {{ $ca.key }}
        path: ca.crt
  {{- end }}
- name: custom-ca-bundle
  emptyDir:
    sizeLimit: 5Mi
{{- end -}}

{{/* volumeMount (a list item) for the application container. */}}
{{- define "duplo-ai-helpdesk.customCA.volumeMount" -}}
- name: custom-ca-bundle
  mountPath: {{ .root.Values.global.customCA.bundleMountPath }}
  readOnly: true
{{- end -}}

{{/*
Env (list items) for the application container. Rendered before the component's extraEnv so a
user can still override any of them.
*/}}
{{- define "duplo-ai-helpdesk.customCA.env" -}}
{{- $bundle := include "duplo-ai-helpdesk.customCA.bundlePath" . -}}
# OpenSSL-based clients (.NET on Linux, Python ssl, Go via SSL_CERT_FILE)
- name: SSL_CERT_FILE
  value: {{ $bundle | quote }}
# Python requests / httpx
- name: REQUESTS_CA_BUNDLE
  value: {{ $bundle | quote }}
# curl and git
- name: CURL_CA_BUNDLE
  value: {{ $bundle | quote }}
- name: GIT_SSL_CAINFO
  value: {{ $bundle | quote }}
# Node.js (appends to its built-in roots)
- name: NODE_EXTRA_CA_CERTS
  value: {{ $bundle | quote }}
{{- end -}}
