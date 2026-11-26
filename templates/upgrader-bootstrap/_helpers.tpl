{{/*
Name shared by the bootstrap hook's ServiceAccount, Role, RoleBinding, ConfigMap and Job.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.name" -}}
{{- printf "%s-upgrader-bootstrap" (include "duplo-ai-helpdesk.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The hook events every bootstrap object runs on. One definition, so the objects cannot run on different events.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.hook" -}}
post-install,post-upgrade
{{- end }}

{{/*
"true" when the bootstrap objects render. Off when a CronJob in the namespace already runs the upgrader image, by its
quay name or a mirror's upgrader.bootstrap.image.repository, so a managed install creates no hook RBAC on each upgrade.
lookup is empty under helm template, so a render there always carries them.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.enabled" -}}
{{- $b := .Values.upgrader.bootstrap }}
{{- if $b.enabled }}
{{- if ne (toString $b.mode) "install-if-missing" }}
{{- fail (printf "upgrader.bootstrap.mode %q is unsupported. install-if-missing is the only mode" (toString $b.mode)) }}
{{- end }}
{{- $managed := false }}
{{- /* get and default, not a field read, since a null image is a nil map. */}}
{{- $image := get $b "image" | default dict }}
{{- $repo := default "duplo-helpdesk-upgrader" (get $image "repository") }}
{{- range $cj := (lookup "batch/v1" "CronJob" .Release.Namespace "").items }}
{{- range $c := dig "spec" "jobTemplate" "spec" "template" "spec" "containers" list $cj }}
{{- if or (contains "duplo-helpdesk-upgrader" (toString $c.image)) (contains $repo (toString $c.image)) }}{{ $managed = true }}{{ end }}
{{- end }}
{{- end }}
{{- if not $managed }}true{{ end }}
{{- end }}
{{- end }}

{{/*
"true" when this release renders a namespaced Role. Each one is named by its own chart, so the upgrader's by-name grant
cannot cover it and it needs namespaceScopeExtensions.subchartRbac. Gates mirror each Role template's own.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.subchartRbac" -}}
{{- $v := .Values }}
{{- $lf := index $v "langfuse-stack" }}
{{- $pg := and (dig "postgresql" "deploy" false $lf) (dig "postgresql" "rbac" "create" false $lf) }}
{{- $redis := and (dig "redis" "deploy" false $lf) (dig "redis" "rbac" "create" false $lf) }}
{{- if or
  (and $v.installer.enabled $v.installer.rbac.create)
  (and $v.collector.enabled $v.collector.rbac.namespaced.rules)
  (include "duplo-ai-helpdesk.duploAgent.rbacCreate" .)
  (and $v.mongodb.enabled (dig "rbac" "create" false $v.mongodb))
  (and $lf.enabled (or $pg $redis)) }}true{{ end }}
{{- end }}

{{/*
"true" when a Role here grants create on serviceaccounts/token, which the upgrader can manage only while holding it.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.serviceAccountToken" -}}
{{- if and .Values.installer.enabled .Values.installer.rbac.create .Values.installer.rbac.serviceAccountToken }}true{{ end }}
{{- end }}

{{/*
The upgrader chart values the hook hands the binary, as JSON: this release's name, its pin and tolerations when set,
provenance marking the upgrader as one this hook installed, and a namespaceScopeExtensions flag for each object this
release renders that the upgrader's base Role cannot manage, with upgrader.bootstrap.values merged over the top. JSON
keeps the pin off the `tenantname: ` lines the nodeSelector tests count. rbac.clusterScope is the binary's to force.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.values" -}}
{{- $exts := dict
  "subchartRbac" (eq (include "duplo-ai-helpdesk.upgraderBootstrap.subchartRbac" .) "true")
  "serviceAccountToken" (eq (include "duplo-ai-helpdesk.upgraderBootstrap.serviceAccountToken" .) "true")
  "gkeHealthCheckPolicy" (eq (toString .Values.gateway.enabled) "true") }}
{{- $v := dict "releaseName" .Release.Name "provenance" "chart-bootstrap" "rbac" (dict "namespaceScopeExtensions" $exts) }}
{{- with include "duplo-ai-helpdesk.releaseNodeSelector" . | fromYaml }}{{ $_ := set $v "nodeSelector" . }}{{ end }}
{{- with .Values.tolerations }}{{ $_ := set $v "tolerations" . }}{{ end }}
{{- $v = mergeOverwrite $v (deepCopy (default (dict) .Values.upgrader.bootstrap.values)) }}
{{- if include "duplo-ai-helpdesk.duploAgent.rbacCreate" . }}
{{- /* Kubernetes requires the upgrader to hold the agent permission before it can grant it. */}}
{{- $rbac := get $v "rbac" | default dict }}
{{- $namespaceScope := get $rbac "namespaceScopeExtensions" | default dict }}
{{- if not (hasKey $namespaceScope "subchartRbac") }}
{{- $_ := set $namespaceScope "subchartRbac" true }}
{{- end }}
{{- $_ := set $rbac "namespaceScopeExtensions" $namespaceScope }}
{{- $extraRules := get $rbac "extraRules" | default list }}
{{- $agentRules := include "duplo-ai-helpdesk.duploAgent.podStatusRules" . | fromYamlArray }}
{{- $_ := set $rbac "extraRules" (concat $extraRules $agentRules | uniq) }}
{{- $_ := set $v "rbac" $rbac }}
{{- end }}
{{- toJson $v }}
{{- end }}

{{/*
Every verb the upgrader chart grants on a resource it manages.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.manageVerbs" -}}
["get", "list", "watch", "create", "update", "patch", "delete"]
{{- end }}

{{/*
"true" when the cluster serves any version of an API group, taking {root, group}. .Capabilities.APIVersions is live
discovery on install and upgrade and lists group/version and group/version/Kind. The upgrader chart's Role gates the
same groups the same way and this Role must hold every rule of that one, so the two stay in step. A rule for a group
the cluster never served is one the installing identity cannot hold, so the escalation check refuses to let it grant it.
*/}}
{{- define "duplo-ai-helpdesk.upgraderBootstrap.servesGroup" -}}
{{- $prefix := printf "%s/" .group -}}
{{- range .root.Capabilities.APIVersions -}}
{{- if hasPrefix $prefix . -}}true{{- break -}}{{- end -}}
{{- end -}}
{{- end }}
