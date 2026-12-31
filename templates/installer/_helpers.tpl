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
{{- $n := "" -}}
{{- if .name -}}{{- $n = .name | lower -}}{{- end -}}
{{- if or (eq $n "licensing__consoleurl") (eq $n "licensing__trustdevlicenseserver") -}}true{{- end -}}
{{- end -}}

{{- define "duplo-ai-helpdesk.isInstallerConsoleEnvName" -}}
{{- if .name -}}
{{- if has .name (list "LICENSE_SERVER_URL" "URL_ROUTE_URL" "CHANNELS_BASE_URL" "CHANNELS_BUCKET") -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Effective license-console settings as JSON. licensing.console selects a licensing.consoles block. Each installer console
key that is set overrides that one field of the block, and each empty key takes the block's field, so values that set
only some keys (accepted before DUPLOAI-6193) still render. "filled" lists the installer keys taken from the block when
a set key names something other than the block, for the NOTES warning. While installer.licenseServerUrl names a console
other than the block's, a backend.extraEnv Licensing__TrustDevLicenseServer gives the trust flag. A missing block, a
missing field, a mismatched backend.extraEnv console entry, or an installer.extraEnv entry naming a console variable
or CHANNELS_BUCKETS fails.
*/}}
{{- define "duplo-ai-helpdesk.licenseConsole" -}}
{{- range .Values.installer.extraEnv -}}
{{- if eq (include "duplo-ai-helpdesk.isInstallerConsoleEnvName" .) "true" -}}
{{- fail (printf "installer.extraEnv cannot set %s. The license console comes from licensing.console" .name) -}}
{{- end -}}
{{- if eq (.name | toString) "CHANNELS_BUCKETS" -}}
{{- fail "installer.extraEnv cannot set CHANNELS_BUCKETS. Set installer.channelsBuckets" -}}
{{- end -}}
{{- end -}}
{{- $licensing := .Values.licensing | default dict -}}
{{- $name := $licensing.console | default "" | toString | trim -}}
{{- if not $name -}}
{{- fail "licensing.console is empty" -}}
{{- end -}}
{{- $consoles := $licensing.consoles | default dict -}}
{{- if not (hasKey $consoles $name) -}}
{{- fail (printf "licensing.console %s names no licensing.consoles block" $name) -}}
{{- end -}}
{{- $block := index $consoles $name | default dict -}}
{{- range $field := list "url" "urlRouteUrl" "channelsBaseUrl" "channelsBucket" -}}
{{- if not (index $block $field | default "" | toString | trim) -}}
{{- fail (printf "licensing.consoles.%s.%s is missing" $name $field) -}}
{{- end -}}
{{- end -}}
{{- if not (hasKey $block "trustDevKey") -}}
{{- fail (printf "licensing.consoles.%s.trustDevKey is missing" $name) -}}
{{- end -}}
{{- if not (kindIs "bool" $block.trustDevKey) -}}
{{- fail (printf "licensing.consoles.%s.trustDevKey must be true or false" $name) -}}
{{- end -}}
{{- /* Each installer console key and the licensing.consoles field it overrides. */ -}}
{{- $installerKeys := list (list "licenseServerUrl" "url") (list "urlRouteUrl" "urlRouteUrl") (list "channelsBaseUrl" "channelsBaseUrl") (list "channelsBucket" "channelsBucket") -}}
{{- $resolved := dict -}}
{{- $differs := false -}}
{{- $filled := list -}}
{{- range $installerKeys -}}
{{- $key := index . 0 -}}
{{- $field := index . 1 -}}
{{- $fromBlock := index $block $field | toString | trim -}}
{{- $v := index $.Values.installer $key | default "" | toString | trim -}}
{{- if $v -}}
{{- if ne $v $fromBlock -}}{{- $differs = true -}}{{- end -}}
{{- else -}}
{{- $v = $fromBlock -}}
{{- $filled = append $filled (printf "installer.%s" $key) -}}
{{- end -}}
{{- $_ := set $resolved $field $v -}}
{{- end -}}
{{- /* NOTES warns only when keys were taken from the block beside set keys naming something else. */ -}}
{{- if not $differs -}}
{{- $filled = list -}}
{{- end -}}
{{- $url := $resolved.url -}}
{{- $trust := ternary "true" "false" $block.trustDevKey -}}
{{- $fromUrl := "" -}}
{{- $fromTrust := "" -}}
{{- range .Values.backend.extraEnv -}}
{{- $n := "" -}}
{{- if .name -}}{{- $n = .name | lower -}}{{- end -}}
{{- if eq $n "licensing__consoleurl" -}}
{{- $v := "" -}}
{{- if and (not .valueFrom) (kindIs "string" .value) -}}
{{- $v = .value | trim -}}
{{- end -}}
{{- if not $v -}}
{{- fail "backend.extraEnv Licensing__ConsoleUrl needs a value so it can match the selected license console" -}}
{{- end -}}
{{- if and $fromUrl (ne $fromUrl $v) -}}
{{- fail "backend.extraEnv sets Licensing__ConsoleUrl more than once and the URLs differ" -}}
{{- end -}}
{{- $fromUrl = $v -}}
{{- end -}}
{{- if eq $n "licensing__trustdevlicenseserver" -}}
{{- $v := "" -}}
{{- if not .valueFrom -}}
{{- if kindIs "string" .value -}}
{{- $v = .value | trim -}}
{{- else if kindIs "bool" .value -}}
{{- $v = ternary "true" "false" .value -}}
{{- end -}}
{{- end -}}
{{- if not $v -}}
{{- fail "backend.extraEnv Licensing__TrustDevLicenseServer needs a value so it can match the selected license console" -}}
{{- end -}}
{{- if and $fromTrust (ne $fromTrust $v) -}}
{{- fail "backend.extraEnv sets Licensing__TrustDevLicenseServer more than once and the values differ" -}}
{{- end -}}
{{- $fromTrust = $v -}}
{{- end -}}
{{- end -}}
{{- if and $fromUrl (ne $fromUrl $url) -}}
{{- fail (printf "backend.extraEnv Licensing__ConsoleUrl %s differs from the selected license console %s" $fromUrl $url) -}}
{{- end -}}
{{- /* With installer.licenseServerUrl naming another console, that console is the operator's, so a backend.extraEnv
trust value (how values before DUPLOAI-6193 set it) names its trust rather than conflicting with the block. On the
block's own console URL, whatever the other keys say, the trust flag still has to match the block. */ -}}
{{- if and (ne $url ($block.url | toString | trim)) $fromTrust -}}
{{- if not (has ($fromTrust | lower) (list "true" "false")) -}}
{{- fail (printf "backend.extraEnv Licensing__TrustDevLicenseServer %s must be true or false" $fromTrust) -}}
{{- end -}}
{{- $trust = $fromTrust | lower -}}
{{- else if and $fromTrust (ne $fromTrust $trust) -}}
{{- fail (printf "backend.extraEnv Licensing__TrustDevLicenseServer %s differs from the selected license console %s" $fromTrust $trust) -}}
{{- end -}}
{{- $out := dict "console" $name "trustDevKey" $trust "filled" $filled -}}
{{- toJson (merge $out $resolved) -}}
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
