{{/*
Installer selector labels. A component of its own, so the backend selector the installer and
apply-license-token.sh use never matches the installer's pod.
*/}}
{{- define "duplo-ai-helpdesk.installer.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: installer
{{- end }}

{{/*
Name shared by the installer's StatefulSet, Service, Role and RoleBinding, and its ServiceAccount's default.
The StatefulSet labels its pod controller-revision-hash with this name plus a revision hash, and that value has to
fit in 63 characters, so the name stops at 52. fullname is already cut to 63, and -installer would push past that.
*/}}
{{- define "duplo-ai-helpdesk.installer.name" -}}
{{- printf "%s-installer" (include "duplo-ai-helpdesk.fullname" . | trunc 42 | trimSuffix "-") }}
{{- end }}

{{/*
The ServiceAccount the installer runs as. With create false the name is required, where the other components fall back
to default, since the namespace's default ServiceAccount would hand the installer's grant to every pod that runs as it.
*/}}
{{- define "duplo-ai-helpdesk.installer.serviceAccountName" -}}
{{- if .Values.installer.serviceAccount.create }}
{{- default (include "duplo-ai-helpdesk.installer.name" .) .Values.installer.serviceAccount.name }}
{{- else if .Values.installer.serviceAccount.name }}
{{- .Values.installer.serviceAccount.name }}
{{- else }}
{{- $why := "so the installer never runs as the namespace's default ServiceAccount" }}
{{- fail (printf "installer.serviceAccount.name is required when installer.serviceAccount.create=false, %s" $why) }}
{{- end }}
{{- end }}

{{/*
The container port's name, which the Service targets. It carries the number because Kubernetes merges a container's
ports on containerPort, so an upgrade that moves the port can leave the old entry beside the new one, and two entries
sharing a name are rejected.
*/}}
{{- define "duplo-ai-helpdesk.installer.portName" -}}
{{- printf "http-%d" (.Values.installer.port | int) }}
{{- end }}

{{/*
The installer's in-namespace URL through its Service, which the backend reads as Extensions__InstallerUrl
*/}}
{{- define "duplo-ai-helpdesk.installer.url" -}}
{{- printf "http://%s:%d" (include "duplo-ai-helpdesk.installer.name" .) (.Values.installer.port | int) }}
{{- end }}

{{- define "duplo-ai-helpdesk.isConsoleEnvName" -}}
{{- if .name -}}
{{- if eq (.name | lower) "licensing__consoleurl" -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The license server the backend and the installer both get.
*/}}
{{- define "duplo-ai-helpdesk.consoleUrl" -}}
{{- range .Values.installer.extraEnv -}}
{{- if eq .name "LICENSE_SERVER_URL" -}}
{{- fail "installer.extraEnv cannot set LICENSE_SERVER_URL. installer.licenseServerUrl is that URL" -}}
{{- end -}}
{{- end -}}
{{- $fromEnv := "" -}}
{{- range .Values.backend.extraEnv -}}
{{- if eq (include "duplo-ai-helpdesk.isConsoleEnvName" .) "true" -}}
{{- $url := "" -}}
{{- if and (not .valueFrom) (kindIs "string" .value) -}}
{{- $url = .value | trim -}}
{{- end -}}
{{- if not $url -}}
{{- fail "backend.extraEnv Licensing__ConsoleUrl needs a value so it can match installer.licenseServerUrl" -}}
{{- end -}}
{{- if and $fromEnv (ne $fromEnv $url) -}}
{{- fail "backend.extraEnv sets Licensing__ConsoleUrl more than once and the URLs differ" -}}
{{- end -}}
{{- $fromEnv = $url -}}
{{- end -}}
{{- end -}}
{{- $fromChart := .Values.installer.licenseServerUrl | default "" | trim -}}
{{- if and $fromEnv $fromChart (ne $fromEnv $fromChart) -}}
{{- fail "Licensing__ConsoleUrl and installer.licenseServerUrl must be the same URL" -}}
{{- end -}}
{{- if $fromEnv -}}{{- $fromEnv -}}{{- else -}}{{- $fromChart -}}{{- end -}}
{{- end -}}

{{/*
The selection ConfigMap the upgrader creates and writes on every run, and the status ConfigMap this chart renders for
the installer to write. Both come from the release name rather than the fullname, since the upgrader derives them from
the release it holds, and fullnameOverride and truncation would move them apart.
*/}}
{{- define "duplo-ai-helpdesk.installer.selectionConfigMapName" -}}
{{- printf "%s-installer-selection" .Release.Name }}
{{- end }}

{{- define "duplo-ai-helpdesk.installer.statusConfigMapName" -}}
{{- printf "%s-installer-status" .Release.Name }}
{{- end }}
