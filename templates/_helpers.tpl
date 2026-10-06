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
Fully qualified name the ClickHouse sub-chart gives its own resources (Service,
Secret, StatefulSet). Mirrors common.names.fullname (vendored in the sub-chart)
exactly, by calling that same shared named template with a context shaped the
way the sub-chart's own templates call it — rather than re-guessing the
<release>-clickhouse convention, which diverges the moment clickhouse.
fullnameOverride is set.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseFullname" -}}
{{- include "common.names.fullname" (dict "Values" .Values.clickhouse "Chart" (dict "Name" "clickhouse") "Release" .Release) -}}
{{- end -}}

{{/*
ClickHouse admin password: clickhouse.auth.password if set, else generated once
and persisted across upgrades by reading it back from this release's own
Secret — same lookup-then-randAlphaNum pattern secret.yaml already uses for
Authentication__JwtSharedSecret and Encryption__MasterKey. This is the single
source of truth for the password: clickhouse.auth.existingSecret (values.yaml)
points the sub-chart at the Secret this value is rendered into, so the
sub-chart never generates a password of its own to drift out of sync with it.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseAdminPassword" -}}
{{- if .Values.clickhouse.auth.password }}
{{- .Values.clickhouse.auth.password }}
{{- else }}
{{- (lookup "v1" "Secret" .Release.Namespace (printf "%s-clickhouse-auth" .Release.Name)) | dig "data" "admin-password" "" | b64dec | default (randAlphaNum 32) }}
{{- end }}
{{- end }}

{{/*
ClickHouse connection string (ADO.NET style, consumed by Duplo.Ai.Common's
ClickHouseAuditOptions), built from explicit host/username/password rather than
deriving the password itself — templates/clickhouse-secret.yaml computes the
password exactly once via clickHouseAdminPassword and passes that same string
in here, so the admin-password key and this connection string's Password=
field can never diverge. (They did during development: calling
clickHouseAdminPassword a second time here, independently, meant its
randAlphaNum fallback generated a different value each call, since nothing
caches it between calls within one render.) Escapes both fields via
clickHouseConnStringValue so a value containing ';', '=', '"' or "'" is still
handled correctly.
Takes a dict: host, username, password.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseConnStringFor" -}}
{{- $username := include "duplo-ai-helpdesk.clickHouseConnStringValue" .username }}
{{- $password := include "duplo-ai-helpdesk.clickHouseConnStringValue" .password }}
{{- printf "Host=%s;Port=8123;Database=audit;Username=%s;Password=%s" .host $username $password }}
{{- end }}

{{/*
Name and key of the Secret the backend should read Audit__ClickHouse__ConnectionString
from as an explicit env var, bypassing envFrom entirely — empty when neither
case applies, meaning the backend relies on envFrom's Secret instead (which only
ever carries this key via secrets.clickHouseConnectionString/externalClickhouse.connectionUrl,
and only when secrets.existingSecret is unset). See the backend Deployment's env block.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseEnvSecretName" -}}
{{- if .Values.clickhouse.enabled }}
{{- printf "%s-clickhouse-auth" .Release.Name }}
{{- else if .Values.externalClickhouse.existingSecret }}
{{- tpl .Values.externalClickhouse.existingSecret . }}
{{- end }}
{{- end }}

{{- define "duplo-ai-helpdesk.clickHouseEnvSecretKey" -}}
{{- if .Values.clickhouse.enabled }}
{{- print "Audit__ClickHouse__ConnectionString" }}
{{- else if .Values.externalClickhouse.existingSecret }}
{{- tpl .Values.externalClickhouse.existingSecretKey . }}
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
{{- /* Drain budgets must stay meaningfully positive: the deployments derive the app's
shutdown ceiling as grace - preStop - margin(30/70), so an undersized grace period
renders a zero or NEGATIVE budget — no drain at all, silently inverting the feature
(and helpdesk backends reject negative MaxWaitSeconds with a CrashLoopBackOff).
Fail at render time instead. */}}
{{- /* Components whose drain values are live: the agent's only count when it deploys. */}}
{{- $drainComponents := list "backend" }}
{{- if .Values.duploAgent.enabled }}{{- $drainComponents = append $drainComponents "duploAgent" }}{{- end }}
{{- if .Values.gracefulDrain.enabled }}
{{- range $name := $drainComponents }}
{{- $c := index $.Values $name }}
{{- $budget := sub (int $c.terminationGracePeriodSeconds) (int $c.preStopSleepSeconds) }}
{{- /* Floor = drainBudget's largest margin (70, "maxwait") + a 30s minimum budget.
       The margins live in duplo-ai-helpdesk.drainBudget below — keep in sync. */}}
{{- if lt $budget 100 }}
{{- fail (printf "%s.terminationGracePeriodSeconds (%v) must exceed %s.preStopSleepSeconds (%v) by at least 100s when gracefulDrain.enabled=true — the derived app drain budget (grace - preStop - 70s margin) would otherwise be zero or negative, i.e. no drain at all." $name $c.terminationGracePeriodSeconds $name $c.preStopSleepSeconds) }}
{{- end }}
{{- end }}
{{- else }}
{{- /* Flag-off floor: the agent's fallback grace must be a positive number — a nulled or
       non-numeric value coerces to 0, making every agent pod deletion an instant SIGKILL. */}}
{{- if and .Values.duploAgent.enabled (lt (int .Values.gracefulDrain.fallbackGracePeriodSeconds) 1) }}
{{- fail "gracefulDrain.fallbackGracePeriodSeconds must be a positive number of seconds (it is the duplo-agent's terminationGracePeriodSeconds while gracefulDrain.enabled=false)." }}
{{- end }}
{{- /* Flag-off upgrade guard: unlike the backend (which never had the field), the agent's
       terminationGracePeriodSeconds WAS live before this feature, and with the flag off the
       pod now renders fallbackGracePeriodSeconds instead. An install that had raised the
       agent knob would silently lose its drain window on upgrade, so fail at render time
       and name the one-line values edit that fixes it. Tuned-to-the-fallback and
       left-at-the-chart-default are both no-ops here, so neither fails. */}}
{{- $agentGraceDefault := int (include "duplo-ai-helpdesk.duploAgent.defaultGracePeriodSeconds" .) }}
{{- $agentGrace := int .Values.duploAgent.terminationGracePeriodSeconds }}
{{- if and .Values.duploAgent.enabled (ne $agentGrace $agentGraceDefault) (ne $agentGrace (int .Values.gracefulDrain.fallbackGracePeriodSeconds)) }}
{{- fail (printf "duploAgent.terminationGracePeriodSeconds (%v) is set but IGNORED while gracefulDrain.enabled=false — the agent pod renders gracefulDrain.fallbackGracePeriodSeconds (%v) instead, so the override would be silently dropped. Move the value to gracefulDrain.fallbackGracePeriodSeconds, or set gracefulDrain.enabled=true (drain-capable images required — see values.yaml)." .Values.duploAgent.terminationGracePeriodSeconds .Values.gracefulDrain.fallbackGracePeriodSeconds) }}
{{- end }}
{{- end }}
{{- /* A PDB with maxUnavailable 0 blocks ALL voluntary evictions (deadlocking node drains
       against the drain grace period), and nil renders a PDB the API server rejects. */}}
{{- range $name := $drainComponents }}
{{- $pdb := (index $.Values $name).podDisruptionBudget }}
{{- if and $pdb.enabled (lt (int $pdb.maxUnavailable) 1) }}
{{- fail (printf "%s.podDisruptionBudget.maxUnavailable must be >= 1 when the PDB is enabled — 0 blocks all voluntary evictions and deadlocks node drains; unset renders an invalid PDB." $name) }}
{{- end }}
{{- end }}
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
{{/*
Rolling-update strategy shared by the two drain-aware Deployments (backend, duplo-agent).
Context: dict with "root" ($) and "component" (.Values.backend / .Values.duploAgent).
maxUnavailable:0 needs spare capacity for the surge pod — on a full node group the surge
stays Pending, no old pod is freed to make room, and the rollout stalls until
progressDeadlineSeconds trips. With gracefulDrain on, an old pod may legitimately sit in
Terminating for the full grace period, so the progress deadline is raised to
grace + 600s — at the k8s default 600s anything watching `kubectl rollout status` or
`helm upgrade --atomic` could read a mid-drain rollout as failed and roll back.
NOTE: with maxUnavailable:0 the surge pod mounts the component's PVC while the old pod
still holds it — fine on the chart's default ReadWriteMany accessModes, but a
ReadWriteOnce storage class hard-deadlocks the rollout until the progress deadline.
*/}}
{{- define "duplo-ai-helpdesk.rolloutStrategy" -}}
strategy:
  type: RollingUpdate
  rollingUpdate:
    maxUnavailable: 0
    maxSurge: 1
{{- if .root.Values.gracefulDrain.enabled }}
progressDeadlineSeconds: {{ add (int .component.terminationGracePeriodSeconds) 600 }}
{{- end }}
{{- end }}

{{/*
Chart-default duploAgent.terminationGracePeriodSeconds. Hardcoded because a template sees
only the MERGED values, never values.yaml's defaults, and validateRequired's flag-off
upgrade guard has to tell "the operator set this" apart from "the chart shipped this".
Keep in sync with values.yaml duploAgent.terminationGracePeriodSeconds — drift makes the
default-values render fail loudly (CI renders it on every push), never silently.
*/}}
{{- define "duplo-ai-helpdesk.duploAgent.defaultGracePeriodSeconds" -}}1800{{- end }}

{{/*
Derived app drain budget: terminationGracePeriodSeconds - preStopSleepSeconds - margin.
Context: dict with "component" and "kind" ("shutdown" -> 30s margin for the rest of host
shutdown; "maxwait" -> 70s, staying under the shutdown ceiling). The margins are mapped
HERE, not at call sites, so validateRequired's 100s floor (= maxwait margin 70 + 30s
minimum budget, defined above in this file) cannot silently drift from them.
validateRequired guarantees the result is positive whenever gracefulDrain is enabled, so
this can never emit a zero/negative budget (which would mean NO drain, silently
inverting the feature).
*/}}
{{- define "duplo-ai-helpdesk.drainBudget" -}}
{{- $margin := eq .kind "shutdown" | ternary 30 70 -}}
{{- sub (sub (int .component.terminationGracePeriodSeconds) (int .component.preStopSleepSeconds)) $margin -}}
{{- end }}

{{/*
preStop hook shared by the drain-aware Deployments (only rendered when
gracefulDrain.enabled — callers gate it). Endpoint-propagation only. int, not
`| default 30`: default treats 0 as unset, which would make preStopSleepSeconds: 0
unsettable AND diverge from the drainBudget arithmetic (which already uses int) —
the two paths must agree.
Context: the component dict (.Values.backend / .Values.duploAgent).
*/}}
{{- define "duplo-ai-helpdesk.drainPreStop" -}}
lifecycle:
  preStop:
    exec:
      command: ["/bin/sh", "-c", "sleep {{ int .preStopSleepSeconds }}"]
{{- end }}
