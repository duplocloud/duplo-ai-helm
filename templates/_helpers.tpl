{{/*
Expand the name of the chart.
*/}}
{{- define "duplo-ai-helpdesk.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "duplo-ai-helpdesk.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart label value.
*/}}
{{- define "duplo-ai-helpdesk.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "duplo-ai-helpdesk.labels" -}}
helm.sh/chart: {{ include "duplo-ai-helpdesk.chart" . }}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels (shared base)
*/}}
{{- define "duplo-ai-helpdesk.selectorLabels" -}}
app.kubernetes.io/name: {{ include "duplo-ai-helpdesk.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Backend selector labels
*/}}
{{- define "duplo-ai-helpdesk.backend.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: backend
{{- end }}

{{/*
Frontend selector labels
*/}}
{{- define "duplo-ai-helpdesk.frontend.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: frontend
{{- end }}

{{/*
ServiceAccount name for the backend
*/}}
{{- define "duplo-ai-helpdesk.serviceAccountName" -}}
{{- if .Values.backend.serviceAccount.create }}
{{- default (printf "%s-backend" (include "duplo-ai-helpdesk.fullname" .)) .Values.backend.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.backend.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Name of the Secret to use (existing or managed)
*/}}
{{- define "duplo-ai-helpdesk.secretName" -}}
{{- if .Values.secrets.existingSecret }}
{{- .Values.secrets.existingSecret }}
{{- else }}
{{- printf "%s-secrets" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}
{{- end }}

{{/*
Name of the ConfigMap
*/}}
{{- define "duplo-ai-helpdesk.configMapName" -}}
{{- printf "%s-config" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}

{{/*
Fully-qualified name of the in-cluster MongoDB sub-chart release. Matches the
Bitnami mongodb.fullname in the common case (<release>-mongodb) and is the name of
both the MongoDB Service and the root-password Secret it creates.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.fullname" -}}
{{- printf "%s-mongodb" .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
MongoDB connection string.
When mongodb.enabled=true, constructs the URI from sub-chart auth values.
Otherwise, falls back to secrets.mongoDbConnectionString.
*/}}
{{- define "duplo-ai-helpdesk.mongoConnectionString" -}}
{{- if .Values.mongodb.enabled }}
{{- printf "mongodb://%s:%s@%s-mongodb:27017/?retryWrites=false" .Values.mongodb.auth.rootUser .Values.mongodb.auth.rootPassword .Release.Name }}
{{- else }}
{{- .Values.secrets.mongoDbConnectionString }}
{{- end }}
{{- end }}

{{/*
Quotes a ClickHouse ADO.NET connection-string field value if it contains a
delimiter character, following System.Data.Common.DbConnectionStringBuilder's
quoting rules (the parser ClickHouse.Client's ClickHouseConnection is built on):
wrap in double quotes, doubling any embedded double quote. Without this, a
username/password containing ';' or '=' silently truncates or mis-parses the
field instead of failing loudly.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseConnStringValue" -}}
{{- if or (contains ";" .) (contains "=" .) (contains "\"" .) (contains "'" .) -}}
"{{ . | replace "\"" "\"\"" }}"
{{- else -}}
{{ . }}
{{- end -}}
{{- end -}}

{{/*
ClickHouse connection string (ADO.NET style, consumed by Duplo.Ai.Common's
ClickHouseAuditOptions). When clickhouse.enabled=true, constructs it from the
sub-chart's own auth values and Service name (Bitnami's default HTTP port is
8123). Otherwise, falls back to secrets.clickHouseConnectionString.

An empty clickhouse.auth.password is deliberately rejected here (via `required`)
rather than rendered as-is: the sub-chart auto-generates and stores its own
random admin password when auth.password is left empty (Bitnami's
common.secrets.passwords.manage), so a literal empty password here would embed
a connection string that never matches the real one — and ClickHouseAuditSink
only logs a warning on a failed connection, so that mismatch would otherwise
fail silently instead of at `helm install` time.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseConnectionString" -}}
{{- if .Values.clickhouse.enabled }}
{{- $password := required "clickhouse.auth.password is required when clickhouse.enabled=true — the sub-chart auto-generates its own random password when this is left empty, which this connection string can't know" .Values.clickhouse.auth.password }}
{{- $username := include "duplo-ai-helpdesk.clickHouseConnStringValue" .Values.clickhouse.auth.username }}
{{- $escapedPassword := include "duplo-ai-helpdesk.clickHouseConnStringValue" $password }}
{{- printf "Host=%s-clickhouse;Port=8123;Database=audit;Username=%s;Password=%s" .Release.Name $username $escapedPassword }}
{{- else }}
{{- .Values.secrets.clickHouseConnectionString }}
{{- end }}
{{- end }}

{{/*
Build provenance annotations (omitted when values are empty)
*/}}
{{- define "duplo-ai-helpdesk.buildAnnotations" -}}
{{- if .Values.build.sha }}
duplo.io/build-sha: {{ .Values.build.sha | quote }}
{{- end }}
{{- if .Values.build.ref }}
duplo.io/build-ref: {{ .Values.build.ref | quote }}
{{- end }}
{{- if .Values.build.tag }}
duplo.io/build-tag: {{ .Values.build.tag | quote }}
{{- end }}
{{- end }}

{{/*
Validate required values.
jwtSharedSecret is no longer required when secrets.existingSecret is not set — secret.yaml
auto-generates and persists it (same lookup-and-reuse pattern as encryptionMasterKey) so it
survives helm upgrade without invalidating already-issued tokens. existingSecret consumers are
still responsible for setting Authentication__JwtSharedSecret themselves, since the chart never
manages that Secret's contents.
Fails if nfs-server is enabled alongside an explicit storageClass (conflicting config).
*/}}
{{- define "duplo-ai-helpdesk.validateRequired" -}}
{{- $nfsServer := index .Values "nfs-server" }}
{{- if and $nfsServer.enabled .Values.backend.persistence.storageClass }}
{{- fail "nfs-server.enabled=true conflicts with backend.persistence.storageClass being set. Use an external StorageClass OR the in-cluster NFS server, not both. Set nfs-server.enabled=false to use the external StorageClass." }}
{{- end }}
{{- if and .Values.backend.persistence.enabled (not $nfsServer.enabled) (not .Values.backend.persistence.storageClass) (not .Values.backend.persistence.existingClaim) }}
{{- fail "backend.persistence is enabled but no storage is configured. Either set nfs-server.enabled=true for in-cluster NFS, set backend.persistence.storageClass to an external StorageClass (e.g. efs-sc), or set backend.persistence.existingClaim to use a pre-existing PVC." }}
{{- end }}
{{- if .Values.internalIngress.enabled }}
{{- range .Values.internalIngress.paths }}
{{- if and (eq .service "duplo-agent") (not $.Values.duploAgent.enabled) }}
{{- fail "internalIngress has a path routing to 'duplo-agent' but duploAgent.enabled=false. Set duploAgent.enabled=true or remove the duplo-agent path from internalIngress.paths." }}
{{- end }}
{{- if and (eq .service "helpdesk-mcp") (not $.Values.helpdeskMcp.enabled) }}
{{- fail "internalIngress has a path routing to 'helpdesk-mcp' but helpdeskMcp.enabled=false. Set helpdeskMcp.enabled=true or remove the helpdesk-mcp path from internalIngress.paths." }}
{{- end }}
{{- if and (eq .service "core-mcp") (not $.Values.coreMcp.enabled) }}
{{- fail "internalIngress has a path routing to 'core-mcp' but coreMcp.enabled=false. Set coreMcp.enabled=true or remove the core-mcp path from internalIngress.paths." }}
{{- end }}
{{- end }}
{{- end }}
{{- if .Values.collector.enabled }}
{{- if empty .Values.collector.product.instance }}
{{- fail "collector.product.instance is required when collector.enabled=true. Set a unique operator-provided value per cloud environment and cloud identity." }}
{{- end }}
{{- if empty .Values.collector.serviceAccount.irsaRoleArn }}
{{- fail "collector.serviceAccount.irsaRoleArn is required when collector.enabled=true. Set the target IAM role ARN used by collector cloud identity." }}
{{- end }}
{{- end }}
{{- if .Values.gateway.enabled }}
{{- if empty .Values.gateway.className }}
{{- fail "gateway.className is required when gateway.enabled=true. Default is \"gke-l7-global-external-managed\" for GCP GKE. Enable the Gateway API controller with: gcloud container clusters update <CLUSTER> --gateway-api=standard --region=<REGION>" }}
{{- end }}
{{- if and (empty .Values.gateway.tls.certMap) (empty .Values.gateway.tls.preSharedCerts) (empty .Values.gateway.tls.secretName) }}
{{- fail "The external Gateway is HTTPS-only and requires a TLS certificate source. Set exactly one of: gateway.tls.certMap (Certificate Manager), gateway.tls.preSharedCerts (Google-managed SSL cert), or gateway.tls.secretName (Kubernetes TLS Secret)." }}
{{- end }}
{{- if empty .Values.config.authFrontendBaseUrl }}
{{- fail "config.authFrontendBaseUrl is required when gateway.enabled=true. It is used as the primary HTTPRoute hostname." }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Slack Backend selector labels
*/}}
{{- define "duplo-ai-helpdesk.slackBackend.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: slack-backend
{{- end }}

{{/*
Name of the Slack Backend Secret to use (existing or chart-managed)
*/}}
{{- define "duplo-ai-helpdesk.slackBackend.secretName" -}}
{{- if .Values.slackBackend.envFromSecret.existingSecret }}
{{- .Values.slackBackend.envFromSecret.existingSecret }}
{{- else }}
{{- .Values.slackBackend.envFromSecret.secretName }}
{{- end }}
{{- end }}

{{/*
Teams Backend selector labels
*/}}
{{- define "duplo-ai-helpdesk.teamsBackend.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: teams-backend
{{- end }}

{{/*
Name of the Teams Backend Secret to use (existing or chart-managed)
*/}}
{{- define "duplo-ai-helpdesk.teamsBackend.secretName" -}}
{{- if .Values.teamsBackend.envFromSecret.existingSecret }}
{{- .Values.teamsBackend.envFromSecret.existingSecret }}
{{- else }}
{{- .Values.teamsBackend.envFromSecret.secretName }}
{{- end }}
{{- end }}

{{/*
DuploAgent selector labels
*/}}
{{- define "duplo-ai-helpdesk.duploAgent.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: duplo-agent
{{- end }}

{{/*
DuploMcpServer selector labels
*/}}
{{- define "duplo-ai-helpdesk.duploMcpServer.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: mcp-server
{{- end }}

{{/*
HelpdeskMcp selector labels
*/}}
{{- define "duplo-ai-helpdesk.helpdeskMcp.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: helpdesk-mcp
{{- end }}

{{/*
CoreMcp selector labels
*/}}
{{- define "duplo-ai-helpdesk.coreMcp.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: core-mcp
{{- end }}

{{/*
Collector selector labels
*/}}
{{- define "duplo-ai-helpdesk.collector.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: analytics-collector
{{- end }}

{{/*
ServiceAccount name for the duploAgent
*/}}
{{- define "duplo-ai-helpdesk.duploAgent.serviceAccountName" -}}
{{- if .Values.duploAgent.serviceAccount.create }}
{{- default (printf "%s-duplo-agent" (include "duplo-ai-helpdesk.fullname" .)) .Values.duploAgent.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.duploAgent.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
ServiceAccount name for the Bedrock subscription Job
*/}}
{{- define "duplo-ai-helpdesk.bedrockSubscription.serviceAccountName" -}}
{{- if .Values.bedrockSubscription.serviceAccount.create }}
{{- default (printf "%s-bedrock-subscription" (include "duplo-ai-helpdesk.fullname" .)) .Values.bedrockSubscription.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.bedrockSubscription.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
ServiceAccount name for the collector
*/}}
{{- define "duplo-ai-helpdesk.collector.serviceAccountName" -}}
{{- if .Values.collector.serviceAccount.create }}
{{- default (printf "%s-collector" (include "duplo-ai-helpdesk.fullname" .)) .Values.collector.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.collector.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Name of the collector bootstrap ConfigMap
*/}}
{{- define "duplo-ai-helpdesk.collector.configMapName" -}}
{{- printf "%s-collector-bootstrap" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}

{{/*
Name of the frontend custom branding ConfigMap
*/}}
{{- define "duplo-ai-helpdesk.frontend.customConfigMapName" -}}
{{- printf "%s-frontend-custom-config" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}

{{/*
Ingress rule block shared across hosts.
Usage: include "duplo-ai-helpdesk.ingressRule" (dict "host" "hostname" "root" .)
*/}}
{{- define "duplo-ai-helpdesk.ingressRule" -}}
{{- $ctx := .root -}}
- host: {{ .host | quote }}
  http:
    paths:
      {{- range $ctx.Values.ingress.paths }}
      {{- if or (not (eq .service "helpdesk-mcp")) $ctx.Values.helpdeskMcp.enabled }}
      {{- if or (not (eq .service "core-mcp")) $ctx.Values.coreMcp.enabled }}
      - path: {{ .path }}
        pathType: {{ .pathType }}
        backend:
          service:
            {{- if eq .service "backend" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-backend
            port:
              number: {{ $ctx.Values.backend.service.port }}
            {{- else if eq .service "helpdesk-mcp" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-helpdesk-mcp
            port:
              number: {{ $ctx.Values.helpdeskMcp.service.port }}
            {{- else if eq .service "core-mcp" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-core-mcp
            port:
              number: {{ .port | default 8000 }}
            {{- else }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-frontend
            port:
              number: {{ $ctx.Values.frontend.service.port }}
            {{- end }}
      {{- end }}
      {{- end }}
      {{- end }}
{{- end }}