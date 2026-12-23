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
Fails the render if both MongoDB providers are enabled at once. Included from
the top of every mongodb template so the guard fires ahead of any `required`
value checks in those same templates (Helm renders templates in path order, so
templates/mongodb/*.yaml is emitted before templates/validate.yaml — a raw
`required` there would pre-empt this guard's error message).
*/}}
{{- define "duplo-ai-helpdesk.mongodb.validate" -}}
{{- if and .Values.mongodb.enabled .Values.mongodb.selfHosted.enabled -}}
{{- fail "mongodb.enabled and mongodb.selfHosted.enabled are mutually exclusive. The self-hosted StatefulSet is the default (mongodb.selfHosted.enabled=true); to stay on the Bitnami sub-chart, set mongodb.enabled=true and mongodb.selfHosted.enabled=false." -}}
{{- end -}}
{{- end }}

{{/*
Fully-qualified name of the Bitnami MongoDB sub-chart release. Matches the
Bitnami mongodb.fullname in the common case (<release>-mongodb) and is the name of
both the MongoDB Service and the root-password Secret it creates.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.fullname" -}}
{{- printf "%s-mongodb" .Release.Name | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Fully-qualified name of the self-hosted MongoDB StatefulSet, Service, and Secret.
Deliberately distinct from the Bitnami sub-chart's name so the two providers can
co-exist side by side during a mongodump/mongorestore migration and never collide
on PVC, Service, StatefulSet, or Deployment names. At most 52 characters, as installer.name is: the StatefulSet
controller labels each pod with the name plus an 11-character revision hash, and a label value stops at 63.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.selfHostedFullname" -}}
{{- printf "%s-mongodb-selfhosted" (.Release.Name | trunc 33 | trimSuffix "-") }}
{{- end }}

{{/*
The MongoDB root password, raw (mongoConnectionString URL-encodes it). For the self-hosted provider:
mongodb.auth.rootPassword when set; otherwise the password the release already uses,
read from the Bitnami Secret (mongodb.auth.existingSecret, else <release>-mongodb, key mongodb-root-password) or from
the self-hosted Secret; otherwise a new random one. The result is written back to mongodb.auth.rootPassword, so the
Secrets and the backend's connection string read the same value in one render. A Bitnami release that moves to the
self-hosted provider keeps its password, so the restored data, the root user and the backend all agree.
With secrets.existingSecret the backend's connection string comes from that Secret instead, so a generated password
would never match it: when the render can see that Secret and finds no password, it fails. helm template and lint
see no cluster, so they still render a generated one.
The Bitnami sub-chart reads mongodb.auth.existingSecret itself and ignores rootPassword, so for that provider the
Secret wins over rootPassword, and no password is ever generated: the sub-chart would not know it, so finding none fails the render. When the render
cannot read the Secret (helm template, client-side --dry-run, Argo CD) rootPassword is used if set, else it fails.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.rootPassword" -}}
{{- $auth := .Values.mongodb.auth -}}
{{- $bitnamiProvider := .Values.mongodb.enabled -}}
{{- if or (not $auth.rootPassword) (and $bitnamiProvider $auth.existingSecret) -}}
{{- $bitnami := $auth.existingSecret | default (include "duplo-ai-helpdesk.mongodb.fullname" .) -}}
{{- $pw := (lookup "v1" "Secret" .Release.Namespace $bitnami) | dig "data" "mongodb-root-password" "" | b64dec -}}
{{- if and (not $pw) $bitnamiProvider $auth.existingSecret (not $auth.rootPassword) -}}
{{- fail (printf "mongodb.auth.existingSecret: Secret %q in namespace %q was not found or has no \"mongodb-root-password\" key. Create it before installing; the chart reads it with lookup, so helm template, client-side --dry-run and Argo CD cannot render it: use --dry-run=server, or also set mongodb.auth.rootPassword to the same password." $auth.existingSecret .Release.Namespace) -}}
{{- end -}}
{{- $pw = $pw | default $auth.rootPassword -}}
{{- if and (not $pw) (not $bitnamiProvider) -}}
{{- $pw = (lookup "v1" "Secret" .Release.Namespace (include "duplo-ai-helpdesk.mongodb.selfHostedFullname" .)) | dig "data" "MONGO_INITDB_ROOT_PASSWORD" "" | b64dec -}}
{{- end -}}
{{- if and (not $pw) (not $bitnamiProvider) .Values.secrets.existingSecret (lookup "v1" "Secret" .Release.Namespace .Values.secrets.existingSecret) -}}
{{- fail (printf "secrets.existingSecret (%s) holds the backend's MongoDB__ConnectionString, and no MongoDB root password was found for the self-hosted server to match it. If that connection string names an external MongoDB, set mongodb.selfHosted.enabled=false. If it names the in-cluster server, set mongodb.auth.rootPassword to the password in it." .Values.secrets.existingSecret) -}}
{{- end -}}
{{- if and (not $pw) $bitnamiProvider -}}
{{- fail "mongodb.auth.rootPassword is required with the Bitnami MongoDB sub-chart (mongodb.enabled=true): no password was found in mongodb.auth.existingSecret or the sub-chart's <release>-mongodb Secret, and the sub-chart generates its own, which the backend's connection string cannot know. Set mongodb.auth.rootPassword, or mongodb.auth.existingSecret." -}}
{{- end -}}
{{- if and (not $pw) (not $bitnamiProvider) -}}
{{- $pw = randAlphaNum 32 -}}
{{- end -}}
{{- $_ := set $auth "rootPassword" $pw -}}
{{- end -}}
{{- $auth.rootPassword -}}
{{- end }}

{{/*
"true" when this upgrade dumps a running Bitnami MongoDB for the move to the self-hosted provider: self-hosted is on,
mongodb.selfHosted.migrateFromBitnami is on, and the release namespace still holds the Bitnami workload
(<release>-mongodb: a Deployment in standalone mode, a StatefulSet as a replica set). The lookup is empty under
`helm template` and a client-side dry run, so those render no migration. Helm deletes that workload in the same
upgrade, so this is true for one upgrade only. The dump lands on the self-hosted data volume, so the bootstrap finds it
on whichever start comes next, whatever a later render holds.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.migrateFromBitnami" -}}
{{- if and .Values.mongodb.selfHosted.enabled .Values.mongodb.selfHosted.migrateFromBitnami -}}
{{- $name := include "duplo-ai-helpdesk.mongodb.fullname" . -}}
{{- if or (lookup "apps/v1" "Deployment" .Release.Namespace $name) (lookup "apps/v1" "StatefulSet" .Release.Namespace $name) -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The annotation the self-hosted StatefulSet carries while the dump waits to be restored.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.restorePendingAnnotation" -}}
duplocloud.net/mongodb-restore-pending
{{- end }}

{{/*
"true" while the self-hosted StatefulSet carries restorePendingAnnotation and has no ready replica, and no Bitnami
workload is left to dump. A chart that wrote the dump onto the backup volume set that annotation, and its pod reads
the dump from there, so the StatefulSet keeps that mount until the bootstrap has restored it. A ready pod means the
restore is done, and the next upgrade drops the mount. A Bitnami workload means a new dump onto the data volume,
which supersedes the old one.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.restorePending" -}}
{{- $sh := .Values.mongodb.selfHosted -}}
{{- if and $sh.enabled $sh.migrateFromBitnami (not (include "duplo-ai-helpdesk.mongodb.migrateFromBitnami" .)) -}}
{{- $sts := lookup "apps/v1" "StatefulSet" .Release.Namespace (include "duplo-ai-helpdesk.mongodb.selfHostedFullname" .) -}}
{{- if and $sts (eq (dig "metadata" "annotations" (include "duplo-ai-helpdesk.mongodb.restorePendingAnnotation" .) "" $sts) "true") (not (dig "status" "readyReplicas" 0 $sts)) -}}
true
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The PersistentVolumeClaim the mongodump CronJob writes to, and where a restorePending pod reads its dump.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.dumpClaim" -}}
{{- .Values.mongodbBackup.storage.existingClaim | default (printf "%s-mongodump" (include "duplo-ai-helpdesk.mongodb.fullname" .)) -}}
{{- end }}

{{/*
The self-hosted StatefulSet's data claim, as its volumeClaimTemplates entry "data" names it for pod 0.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.selfHostedDataClaim" -}}
{{- printf "data-%s-0" (include "duplo-ai-helpdesk.mongodb.selfHostedFullname" .) -}}
{{- end }}

{{/*
The migration dump's path below the self-hosted data volume's root, or below the dump volume (and
mongodbBackup.storage.subPath) for a restorePending pod.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.migrationArchive" -}}
helpdesk-migration/bitnami.archive.gz
{{- end }}

{{/*
nodeSelector, tolerations and affinity for the self-hosted mongod pod, as pod spec YAML. The migration dump Job uses
them too. It is the first pod on the data claim, which on a WaitForFirstConsumer storage class pins the volume to the
dump pod's zone, so mongod has to be able to schedule wherever the dump ran.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.selfHostedScheduling" -}}
{{- $sh := .Values.mongodb.selfHosted }}
{{- with include "duplo-ai-helpdesk.nodeSelector" (list . $sh.nodeSelector) | fromYaml }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with concat (default (list) $sh.tolerations) (default (list) .Values.tolerations) }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- if $sh.hardened }}
affinity:
  {{- include "duplo-ai-helpdesk.mongodb.amd64Affinity" $sh.affinity | nindent 2 }}
{{- else }}
{{- with $sh.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Self-hosted MongoDB images. By default (mongodb.selfHosted.hardened) the Docker Hardened
Images tags (linux/amd64 only): a bare mongod server and its compat flavor (mongosh, database
tools, bash) as the tools image for the bootstrap and backups. hardened=false selects the
multi-arch upstream mirror, where one image is both server and tools. Each set names its own
repository, falling back to mongodb.selfHosted.image.repository. The pull policy comes from
mongodb.selfHosted.image in both modes, and a digest replaces its tag.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.selfHostedImageSet" -}}
{{- $sh := .Values.mongodb.selfHosted -}}
{{- toYaml (ternary $sh.hardenedImage $sh.image (eq (toString $sh.hardened) "true")) -}}
{{- end }}

{{- define "duplo-ai-helpdesk.mongodb.selfHostedImage" -}}
{{- $i := include "duplo-ai-helpdesk.mongodb.selfHostedImageSet" . | fromYaml -}}
{{- $repo := $i.repository | default .Values.mongodb.selfHosted.image.repository -}}
{{- if $i.digest -}}
{{ printf "%s@%s" $repo $i.digest }}
{{- else -}}
{{ printf "%s:%s" $repo (toString $i.tag) }}
{{- end -}}
{{- end }}

{{- define "duplo-ai-helpdesk.mongodb.selfHostedToolsImage" -}}
{{- $i := include "duplo-ai-helpdesk.mongodb.selfHostedImageSet" . | fromYaml -}}
{{- $repo := $i.repository | default .Values.mongodb.selfHosted.image.repository -}}
{{- if $i.toolsDigest -}}
{{ printf "%s@%s" $repo $i.toolsDigest }}
{{- else if $i.toolsTag -}}
{{ printf "%s:%s" $repo (toString $i.toolsTag) }}
{{- else -}}
{{ include "duplo-ai-helpdesk.mongodb.selfHostedImage" . }}
{{- end -}}
{{- end }}

{{/*
An affinity with kubernetes.io/arch In [amd64] added to every required node selector term
(or as the only term), for pods on the hardened MongoDB images. Takes the user's affinity.
*/}}
{{- define "duplo-ai-helpdesk.mongodb.amd64Affinity" -}}
{{- $aff := deepCopy (default (dict) .) -}}
{{- $na := deepCopy (default (dict) (get $aff "nodeAffinity")) -}}
{{- $req := deepCopy (default (dict) (get $na "requiredDuringSchedulingIgnoredDuringExecution")) -}}
{{- $arch := dict "key" "kubernetes.io/arch" "operator" "In" "values" (list "amd64") -}}
{{- $terms := list -}}
{{- range (default (list (dict)) (get $req "nodeSelectorTerms")) -}}
{{- $t := deepCopy . -}}
{{- $_ := set $t "matchExpressions" (append (default (list) (get $t "matchExpressions")) $arch) -}}
{{- $terms = append $terms $t -}}
{{- end -}}
{{- $_ := set $req "nodeSelectorTerms" $terms -}}
{{- $_ := set $na "requiredDuringSchedulingIgnoredDuringExecution" $req -}}
{{- $_ := set $aff "nodeAffinity" $na -}}
{{- toYaml $aff -}}
{{- end }}

{{/*
MongoDB connection string. Selects the correct in-cluster hostname based on which
provider is enabled:
  - mongodb.enabled=true            → <release>-mongodb              (Bitnami sub-chart)
  - mongodb.selfHosted.enabled=true → <release>-mongodb-selfhosted   (self-hosted StatefulSet)
Falls back to secrets.mongoDbConnectionString when neither is on (external MongoDB).
The password is URL-encoded so "@", ":" or "/" in it cannot break the URI (a space as %20, which MongoDB
decodes; urlquery's "+" it would not).
*/}}
{{- define "duplo-ai-helpdesk.mongoConnectionString" -}}
{{- if .Values.mongodb.enabled -}}
{{- printf "mongodb://%s:%s@%s:27017/?retryWrites=false" .Values.mongodb.auth.rootUser (include "duplo-ai-helpdesk.mongodb.rootPassword" . | urlquery | replace "+" "%20") (include "duplo-ai-helpdesk.mongodb.fullname" .) -}}
{{- else if .Values.mongodb.selfHosted.enabled -}}
{{- printf "mongodb://%s:%s@%s:27017/?retryWrites=false" .Values.mongodb.auth.rootUser (include "duplo-ai-helpdesk.mongodb.rootPassword" . | urlquery | replace "+" "%20") (include "duplo-ai-helpdesk.mongodb.selfHostedFullname" .) -}}
{{- else -}}
{{- .Values.secrets.mongoDbConnectionString -}}
{{- end -}}
{{- end }}

{{/*
The in-cluster MongoDB Service hostname the backend should wait on. Resolves to
whichever provider is enabled; empty when running against external MongoDB.
*/}}
{{- define "duplo-ai-helpdesk.mongoServiceHost" -}}
{{- if .Values.mongodb.enabled -}}
{{- include "duplo-ai-helpdesk.mongodb.fullname" . -}}
{{- else if .Values.mongodb.selfHosted.enabled -}}
{{- include "duplo-ai-helpdesk.mongodb.selfHostedFullname" . -}}
{{- end -}}
{{- end }}

{{/*
Image reference from a values map with repository, tag and an optional digest; the digest wins when set.
*/}}
{{- define "duplo-ai-helpdesk.imageRef" -}}
{{- if .digest -}}
{{- printf "%s@%s" .repository .digest -}}
{{- else -}}
{{- printf "%s:%s" .repository (toString .tag) -}}
{{- end -}}
{{- end }}

{{/*
Container securityContext for the busybox helper containers (the mongo waits, the Bedrock job's shell copy) and the
Bedrock job itself: nonroot, read-only root, nothing to escalate to.
*/}}
{{- define "duplo-ai-helpdesk.helperSecurityContext" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop:
    - ALL
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{/*
The configured Bedrock subscription image when it is an official AWS CLI image, otherwise empty. Those images are
Amazon Linux. The job's script runs on the Debian 13 busybox copied in from busyboxImage, which cannot load its libc
there ("GLIBC_2.38 not found"), so the hook fails and takes the install or upgrade with it. Charts
before 0.2.25 defaulted to amazon/aws-cli:latest, and a release whose stored values carry every old default still
pins it, so the chart treats such an image as unset rather than failing on it. The official image is amazon/aws-cli
on Docker Hub and aws-cli/aws-cli on ECR Public; the match ignores the registry and case, so mirrors are caught too.
*/}}
{{- define "duplo-ai-helpdesk.bedrockSubscription.ignoredImage" -}}
{{- $image := .Values.bedrockSubscription.image -}}
{{- $repo := lower (toString $image.repository) -}}
{{- if or (eq $repo "amazon/aws-cli") (hasSuffix "/amazon/aws-cli" $repo) (hasSuffix "/aws-cli/aws-cli" $repo) -}}
{{- include "duplo-ai-helpdesk.imageRef" $image -}}
{{- end -}}
{{- end }}

{{/*
The image the Bedrock subscription job runs on: bedrockSubscription.image, or the chart default in place of an
ignored AWS CLI image (see above). A template cannot read the chart's own values.yaml separately from the user's
values, so the default is repeated here. Keep it in step with values.yaml; scripts/test-templates.sh fails if the two
differ.
*/}}
{{- define "duplo-ai-helpdesk.bedrockSubscription.image" -}}
{{- if include "duplo-ai-helpdesk.bedrockSubscription.ignoredImage" . -}}
{{- include "duplo-ai-helpdesk.imageRef" (dict "repository" "quay.io/duplocloud/dhi-awscli" "tag" "2-debian13") -}}
{{- else -}}
{{- include "duplo-ai-helpdesk.imageRef" .Values.bedrockSubscription.image -}}
{{- end -}}
{{- end }}

{{/*
Whether any in-cluster MongoDB provider is enabled. Use this to gate wait-for-mongo
init containers, backup jobs, and any other template that only makes sense when
we're running mongod inside the cluster (as opposed to pointing at external Atlas).
*/}}
{{- define "duplo-ai-helpdesk.mongoInCluster" -}}
{{- if or .Values.mongodb.enabled .Values.mongodb.selfHosted.enabled }}true{{- end }}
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
ClickHouse image. Stored Bitnami values set repository to duplocloud/langfuse-clickhouse and a separate registry.
imageRef would join that repository with this chart's digest, so that repository uses the pinned image. A registry
key beside any other repository that does not already name a registry fails the render. Keep the pinned reference
in step with values.yaml.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseImage" -}}
{{- $image := .Values.clickhouse.image -}}
{{- if eq $image.repository "duplocloud/langfuse-clickhouse" -}}
{{- include "duplo-ai-helpdesk.imageRef" (dict
      "repository" "quay.io/duplocloud/dhi-clickhouse-server"
      "digest" "sha256:5e67aabd16d6d7b3c2ec681aa138b210b9cedb31c6132a6d89df422f8b8e6ffa") -}}
{{- else -}}
{{- $host := index (splitList "/" (default "" $image.repository)) 0 -}}
{{- if and $image.registry (not (or (contains "." $host) (contains ":" $host))) -}}
{{- fail "clickhouse.image.registry is not used. Set clickhouse.image.repository to the full reference, registry included." -}}
{{- end -}}
{{- include "duplo-ai-helpdesk.imageRef" $image -}}
{{- end -}}
{{- end }}

{{/*
fullnameOverride and nameOverride used to rename the Bitnami Service. Langfuse and the backend both require
[release]-clickhouse, so a different name is rejected instead of applied.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseRejectNameOverrides" -}}
{{- if or .Values.clickhouse.fullnameOverride .Values.clickhouse.nameOverride -}}
{{- fail (printf "%s %s"
  "clickhouse.fullnameOverride and clickhouse.nameOverride are not supported."
  "The Service name stays [release]-clickhouse.") -}}
{{- end -}}
{{- end }}

{{/*
Name of the chart-owned ClickHouse Service. The backend connection string and Langfuse both use [release]-clickhouse.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseFullname" -}}
{{- include "duplo-ai-helpdesk.clickHouseRejectNameOverrides" . -}}
{{- printf "%s-clickhouse" .Release.Name -}}
{{- end -}}

{{/*
Name of the ClickHouse StatefulSet. At most 52 characters: the controller labels each pod with this name plus a
revision hash, and a label value stops at 63. The Service keeps the full [release]-clickhouse name.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseStatefulSetName" -}}
{{- include "duplo-ai-helpdesk.clickHouseRejectNameOverrides" . -}}
{{- printf "%s-clickhouse" (.Release.Name | trunc 41 | trimSuffix "-") -}}
{{- end -}}

{{/*
The data claim the Bitnami ClickHouse sub-chart of chart 0.2.x left behind: data-<sub-chart fullname>-shard0-0. The
sub-chart's fullname was the release name when that already held "clickhouse", else [release]-clickhouse, cut to 63.
clickhouse.bitnamiClaim names the claim instead, when it has another name or the chart renders without the cluster.
*/}}
{{- define "duplo-ai-helpdesk.clickhouse.bitnamiClaim" -}}
{{- $fullname := ternary .Release.Name (printf "%s-clickhouse" .Release.Name) (contains "clickhouse" .Release.Name) -}}
{{- .Values.clickhouse.bitnamiClaim | default (printf "data-%s-shard0-0" ($fullname | trunc 63 | trimSuffix "-")) -}}
{{- end -}}

{{/*
"true" when this release should copy the Bitnami ClickHouse history into the chart's ClickHouse: the bundled server
keeps its data on a claim of its own, clickhouse.migrateFromBitnami is on, and the old claim is named in
clickhouse.bitnamiClaim or found by lookup. Renders the import ConfigMap and Job (templates/clickhouse/import-bitnami-*).
Empty again once the import Job of an earlier upgrade has succeeded with the same inputs: Helm keeps that Job, and
lookup finds it, so later upgrades start no pod on the old claim. Deleting the Job makes the next upgrade run it again.
*/}}
{{- define "duplo-ai-helpdesk.clickhouse.importFromBitnami" -}}
{{- $ch := .Values.clickhouse -}}
{{- if and $ch.enabled $ch.migrateFromBitnami $ch.persistence.enabled (not $ch.persistence.existingClaim) -}}
{{- if or $ch.bitnamiClaim (lookup "v1" "PersistentVolumeClaim" .Release.Namespace (include "duplo-ai-helpdesk.clickhouse.bitnamiClaim" .)) -}}
{{- $job := lookup "batch/v1" "Job" .Release.Namespace (include "duplo-ai-helpdesk.clickhouse.importName" .) -}}
{{- $succeeded := ge (int (dig "status" "succeeded" 0 $job)) 1 -}}
{{- $sameInputs := eq (dig "metadata" "annotations" "duplocloud.net/clickhouse-import-inputs" "" $job) (include "duplo-ai-helpdesk.clickhouse.importInputs" .) -}}
{{- if not (and $succeeded $sameInputs) -}}
true
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* Name of the import Job and its ConfigMap. */}}
{{- define "duplo-ai-helpdesk.clickhouse.importName" -}}
{{- printf "%s-clickhouse-import" (include "duplo-ai-helpdesk.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
What a finished import depended on: the old claim, and whether Langfuse was on (with Langfuse off the langfuse database
is not copied). The import Job carries it as an annotation; a change here runs the import again.
*/}}
{{- define "duplo-ai-helpdesk.clickhouse.importInputs" -}}
{{- printf "%s langfuse=%v" (include "duplo-ai-helpdesk.clickhouse.bitnamiClaim" .) (index .Values "langfuse-stack" "enabled") -}}
{{- end -}}

{{/*
Governing Service for the StatefulSet. The Bitnami chart published this name, with the same 63-character truncation, so
an upgrade updates that Service instead of creating a second one.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseHeadless" -}}
{{- $base := printf "%s-clickhouse" .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- $name := printf "%s-headless" $base | trunc 63 | trimSuffix "-" -}}
{{- if eq $name $base }}{{ fail "ClickHouse Service names collide. Use a shorter release name." }}{{ end -}}
{{- $name -}}
{{- end -}}

{{/*
ClickHouse admin password. clickhouse.auth.password when set, otherwise generated once and read back from this
release's Secret on later upgrades, the same lookup-then-randAlphaNum pattern secret.yaml uses for
Authentication__JwtSharedSecret and Encryption__MasterKey. The StatefulSet reads this value from that Secret.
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
Takes a dict: host, username, password, and optionally database (default "audit"; the Langfuse
session-search string passes "langfuse" — same instance and admin credentials, another database).
*/}}
{{- define "duplo-ai-helpdesk.clickHouseConnStringFor" -}}
{{- $username := include "duplo-ai-helpdesk.clickHouseConnStringValue" .username }}
{{- $password := include "duplo-ai-helpdesk.clickHouseConnStringValue" .password }}
{{- printf "Host=%s;Port=8123;Database=%s;Username=%s;Password=%s" .host (.database | default "audit") $username $password }}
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
Whether the audit ClickHouse store is configured: the bundled instance, or any external connection string. The one
condition behind Audit__ClickHouse__Enabled and the collector's connection string entry. Prints "true" or "false".
*/}}
{{- define "duplo-ai-helpdesk.auditClickHouseEnabled" -}}
{{- or .Values.clickhouse.enabled (ne .Values.externalClickhouse.connectionUrl "") (ne .Values.externalClickhouse.existingSecret "") (ne .Values.secrets.clickHouseConnectionString "") -}}
{{- end }}

{{/*
The secretKeyRef (as YAML: name, key and, for the envFrom case, optional) the collector reads the audit ClickHouse
connection string from. Resolves exactly as the backend does: the Secret and key from clickHouseEnvSecretName and
clickHouseEnvSecretKey when either applies; otherwise the key the backend's envFrom reads from the Secret named by
secretName, which the collector has no envFrom for. That key may be missing (the Secret can be the operator's own),
so the fallback is optional: the pod starts and the collector reports the unset variable.
*/}}
{{- define "duplo-ai-helpdesk.clickHouseConnectionStringSecretKeyRef" -}}
{{- $name := include "duplo-ai-helpdesk.clickHouseEnvSecretName" . }}
{{- if $name }}
name: {{ $name }}
key: {{ include "duplo-ai-helpdesk.clickHouseEnvSecretKey" . }}
{{- else }}
name: {{ include "duplo-ai-helpdesk.secretName" . }}
key: Audit__ClickHouse__ConnectionString
optional: true
{{- end }}
{{- end }}

{{/*
The Langfuse project id, read from the single place that defines it: LANGFUSE_INIT_PROJECT_ID in
langfuse-stack.langfuse.additionalEnv, which is what Langfuse seeds itself with on first start
(it generates a cuid of its own when that is unset).

This exists so the backend does not carry a second, independent copy of the same literal. The two
must agree: Langfuse:ClickHouse:ProjectId pins every session-search query to one project, and
project_id leads Langfuse's ClickHouse primary key, so a mismatch does not fail loudly — it filters
on a project that has no traces and the Sessions dashboard renders empty, which is indistinguishable
from "nobody has used it yet". Deriving both from this one value makes that drift impossible rather
than merely documented.

Returns "" when langfuse-stack is disabled or the var is absent; configmap.yaml then omits the key
rather than sending an empty one, leaving the backend's own default in force (session search is
disabled in that case anyway -- Langfuse__ClickHouse__Enabled is gated on langfuse-stack.enabled
too). A values file that overrides additionalEnv drops every LANGFUSE_INIT_* var, since Helm
replaces lists wholesale — validateRequired already fails the render for that case via
LANGFUSE_INIT_USER_EMAIL, so this does not repeat it.
*/}}
{{- define "duplo-ai-helpdesk.langfuseProjectId" -}}
{{- $langfuse := index .Values "langfuse-stack" }}
{{- $projectId := "" }}
{{- if $langfuse.enabled }}
{{- range (default (list) $langfuse.langfuse.additionalEnv) }}
{{- if eq .name "LANGFUSE_INIT_PROJECT_ID" }}
{{- $projectId = .value }}
{{- end }}
{{- end }}
{{- end }}
{{- $projectId }}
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
Fingerprint of the agent shared bearer token AS CONFIGURED, for the duplo-agent pod
annotation. The agent resolves CCA_API_AUTH_TOKEN from secretKeyRef only at container
start, so a rotation that changes the Secret without rolling the agent leaves every
backend call 401ing until someone restarts it by hand.

Deliberately NOT a hash of the whole Secret: the agent reads only CCA_API_AUTH_TOKEN and
CCA_API_AUTH_TOKEN_PREVIOUS, so hashing <release>-secrets would restart the agent — and
drop in-flight streaming turns and shell sessions — whenever OIDC, Mongo, ClickHouse or
licensing changed.

Deliberately NOT a hash of the RESOLVED token either. Resolution ends in randAlphaNum, so
every `include` mints a different value; hashing that would hash a token other than the one
stored, and the hash would change again on the next upgrade once the lookup found the
persisted value — an extra restart of both Deployments for nothing. The configured values
are enough: an auto-generated token never changes after the first install (resource-policy
keep plus the lookup), and every rotation goes through these two values.
*/}}
{{- define "duplo-ai-helpdesk.agentApiAuthTokenChecksum" -}}
{{- printf "%s:%s" (.Values.secrets.agentApiAuthToken | default "") (.Values.secrets.agentApiAuthTokenPrevious | default "") | sha256sum -}}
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
{{- /* secrets.langfuseClickHouseConnectionString was removed: session search is
       gated on langfuse-stack.enabled alone, so a value left set would be silently ignored. Fail
       loudly instead. Only a non-empty value fails -- values files that carry every chart key
       hold it as '', which is harmless. No version in the message: the chart version and
       appVersion differ, and either would read as wrong to someone checking `helm list`. */}}
{{- if .Values.secrets.langfuseClickHouseConnectionString }}
{{- fail "secrets.langfuseClickHouseConnectionString has been removed. External Langfuse ClickHouse is not supported (Audit Logs' externalClickhouse.* is unaffected); Langfuse session search requires langfuse-stack.enabled=true. Remove the value (DUPLOAI-4514)." }}
{{- end }}
{{- /* duploAgent.networkEgress.enabled was removed (DUPLOAI-5259): the backend seeds the Global
       toggle from bootstrap.networkEgress.enabled. An install that set it to true to turn egress on
       would otherwise come up with egress off and nothing saying why, so fail and name the new key.
       false asked for what is now the default, so it still renders. */}}
{{- $legacyEgress := dig "networkEgress" "enabled" nil (.Values.duploAgent | default dict) }}
{{- if and (not (kindIs "invalid" $legacyEgress)) (ne (toString $legacyEgress) "false") }}
{{- fail (printf "duploAgent.networkEgress.enabled has been removed (got %q); set bootstrap.networkEgress.enabled instead. It seeds the Global network-egress toggle on first startup; after that the toggle on Agent Policies -> Network Egress decides (DUPLOAI-5259)." (toString $legacyEgress)) }}
{{- end }}
{{- /* xterm.proxy.port was removed: xterm.service.targetPort now sets the xterm container port,
       Service target and GKE health check. Fail so a value left set is not silently ignored. */}}
{{- if dig "proxy" "port" nil (.Values.xterm | default dict) }}
{{- fail "xterm.proxy.port has been removed; set xterm.service.targetPort instead." }}
{{- end }}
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
{{- /* 1800 = the previous chart's default, which values files carried over from it still hold. */}}
{{- if and .Values.duploAgent.enabled (ne $agentGrace $agentGraceDefault) (ne $agentGrace 1800) (ne $agentGrace (int .Values.gracefulDrain.fallbackGracePeriodSeconds)) }}
{{- fail (printf "duploAgent.terminationGracePeriodSeconds (%v) is set but IGNORED while gracefulDrain.enabled=false — the agent pod renders gracefulDrain.fallbackGracePeriodSeconds (%v) instead, so the override would be silently dropped. Move the value to gracefulDrain.fallbackGracePeriodSeconds, or set gracefulDrain.enabled=true (drain-capable images required — see values.yaml)." .Values.duploAgent.terminationGracePeriodSeconds .Values.gracefulDrain.fallbackGracePeriodSeconds) }}
{{- end }}
{{- end }}
{{- /* The agent's Role grants patch on pods/status across the namespace. Bound to "default", it would
       reach every pod that runs as "default" with its token mounted (frontend, xterm, the Slack and
       Teams backends). */}}
{{- if and .Values.duploAgent.enabled .Values.duploAgent.rbac.create (eq (include "duplo-ai-helpdesk.duploAgent.serviceAccountName" .) "default") }}
{{- fail "duploAgent.rbac.create=true would bind patch on pods/status to the \"default\" service account, which other pods in the namespace run as. Set duploAgent.serviceAccount.create=true or a dedicated duploAgent.serviceAccount.name, or set duploAgent.rbac.create=false." }}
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
{{- $fs := .Values.filestore }}
{{- if and .Values.backend.persistence.enabled (not $nfsServer.enabled) (not $fs.enabled) (not .Values.backend.persistence.storageClass) (not .Values.backend.persistence.existingClaim) }}
{{- fail "backend.persistence is enabled but no storage is configured. Either set nfs-server.enabled=true for in-cluster NFS, set filestore.enabled=true for GCP Filestore, set backend.persistence.storageClass to an external StorageClass (e.g. efs-sc), or set backend.persistence.existingClaim to use a pre-existing PVC." }}
{{- end }}
{{- if and $fs.enabled $nfsServer.enabled }}
{{- fail "filestore.enabled=true and nfs-server.enabled=true are mutually exclusive. Enable only one shared-storage backend." }}
{{- end }}
{{- if and $fs.enabled .Values.backend.persistence.enabled }}
{{- if or .Values.backend.persistence.storageClass .Values.backend.persistence.existingClaim }}
{{- fail "filestore.enabled=true conflicts with backend.persistence.storageClass/existingClaim. Leave both empty; the chart manages the Filestore StorageClass or PV." }}
{{- end }}
{{- /* Fail fast when the Filestore CSI driver is missing. lookup returns nothing offline
     (helm template / client dry-run), so only check when the API server is reachable. Install only: upgrades run as
     the namespaced helpdesk-upgrader ServiceAccount, which cannot read cluster-scoped objects, and there lookup fails
     the render with Forbidden instead of returning nothing (DUPLOAI-5979). The `and` stops at its first false argument,
     so an upgrade makes no lookup here. The cost: an upgrade that turns filestore on for an existing release gets no
     fail-fast, and on a cluster without the driver its PVC stays Pending until helm --wait times out. */}}
{{- if and .Release.IsInstall (lookup "v1" "Namespace" "" "kube-system") (not (lookup "storage.k8s.io/v1" "CSIDriver" "" "filestore.csi.storage.gke.io")) }}
{{- fail "filestore.enabled=true but the filestore.csi.storage.gke.io CSIDriver is not installed. Enable the GKE addon: gcloud container clusters update <cluster> --update-addons=GcpFilestoreCsiDriver=ENABLED" }}
{{- end }}
{{- if $fs.existingInstance.ip }}
{{- if not (and $fs.existingInstance.shareName $fs.existingInstance.instanceName $fs.existingInstance.location) }}
{{- fail "filestore.existingInstance.ip is set; filestore.existingInstance.shareName, instanceName and location are also required." }}
{{- end }}
{{- else if and (not $fs.storageClass.create) (not $fs.storageClass.name) }}
{{- fail "filestore.storageClass.create=false needs filestore.storageClass.name set to the pre-created StorageClass; otherwise the backend PVC asks for the derived <namespace>-<fullname>-filestore class, which nothing creates, and stays Pending. Set the name, set create=true, or set filestore.existingInstance.ip." }}
{{- end }}
{{- end }}
{{- /* The chart always mints the shared token, so enforce no longer depends on a
       second flag. The one remaining way to enforce without a token is an external
       secret that does not carry the keys: the chart skips its own Secret entirely
       in that case, the agent cannot resolve its secretKeyRef, and every agent pod
       stays in CreateContainerConfigError. Fail the render instead -- but only once
       the live Secret is visible and the keys are genuinely wrong, so an install that
       adds them and re-runs gets through. A lookup miss (helm template with no
       cluster, or RBAC that cannot read the Secret) yields an empty dict and the
       guard stays quiet rather than blocking a deploy it cannot verify. */}}
{{- $extSecret := dict }}
{{- if and .Values.duploAgent.apiAuth.enforce .Values.secrets.existingSecret }}
{{- $extSecret = lookup "v1" "Secret" .Release.Namespace .Values.secrets.existingSecret }}
{{- end }}
{{- /* Both keys, and the SAME value in both: one key alone, or two that differ, has the
       agent enforcing a token the backend never sends, so every backend call 401s. */}}
{{- $agentTok := dig "data" "CCA_API_AUTH_TOKEN" "" $extSecret }}
{{- if and $extSecret (or (not $agentTok) (ne $agentTok (dig "data" "Agent__ApiAuthToken" "" $extSecret))) }}
{{- fail (printf "duploAgent.apiAuth.enforce=true with secrets.existingSecret set: the chart does not manage that Secret, so it cannot mint the shared token. Add BOTH Agent__ApiAuthToken and CCA_API_AUTH_TOKEN (same value) to your external secret, restart the backend so it loads them (kubectl -n %s rollout restart deploy/%s-backend), then re-run. (Agent__ApiAuthTokenPrevious and CCA_API_AUTH_TOKEN_PREVIOUS are optional, and only needed while rotating.) Without them the agent cannot resolve its secretKeyRef and every agent pod stays in CreateContainerConfigError. To back enforcement out, set enforce=false and roll it out." .Release.Namespace (include "duplo-ai-helpdesk.fullname" .)) }}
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
{{- if and .Values.collector.auth.enabled (empty .Values.collector.auth.credentials) }}
{{- fail "collector.auth.enabled=true needs collector.auth.credentials, at least one entry (type license or cloud). Add one, or set collector.auth.enabled=false." }}
{{- end }}
{{- if .Values.collector.auth.enabled }}
{{- range $index, $credential := .Values.collector.auth.credentials }}
{{- if kindIs "map" $credential }}
{{- $token := get $credential "token" }}
{{- if and $token (not (contains "{{env." (toString $token))) }}
{{- fail (printf "collector.auth.credentials[%d].token is a literal value and would be rendered in plaintext into the collector ConfigMap. Use tokenFile pointing at a file in a mounted Secret (collector.extraVolumes and collector.extraVolumeMounts). If you must use an environment placeholder such as \"{{env.COLLECTOR_LICENSE_TOKEN}}\", set that variable with valueFrom.secretKeyRef, never a plain value." $index) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- if .Values.qdrant.enabled }}
{{- if not .Values.qdrant.persistence.enabled }}
{{- fail "qdrant.persistence.enabled=false would run Qdrant with no volume, writing the index to the container filesystem where it is lost on every restart — with the pod passing all probes throughout. Qdrant requires persistent storage. Set qdrant.persistence.enabled=true (optionally with qdrant.persistence.storageClass), or set qdrant.enabled=false." }}
{{- end }}
{{- if gt (int .Values.qdrant.replicaCount) 1 }}
{{- fail "qdrant.replicaCount must be 1. This chart does not configure Qdrant clustering (no QDRANT__CLUSTER__ENABLED, no 6335 peer port), so replicas > 1 would run independent Qdrant instances behind one round-robin Service — writes and reads would land on different nodes and return silently incomplete results." }}
{{- end }}
{{- if and .Values.qdrant.auth.existingSecret .Values.qdrant.auth.apiKey }}
{{- fail "qdrant.auth.apiKey and qdrant.auth.existingSecret are mutually exclusive. With existingSecret set the chart creates no Secret and reads the key from it, so apiKey would be silently ignored. Set only one." }}
{{- end }}
{{- if and .Values.qdrant.auth.existingSecret (not .Values.qdrant.auth.existingSecretKey) }}
{{- fail "qdrant.auth.existingSecretKey must name the key in qdrant.auth.existingSecret that holds the Qdrant API key." }}
{{- end }}
{{- end }}
{{- if .Values.gateway.enabled }}
{{- if empty .Values.gateway.className }}
{{- fail "gateway.className is required when gateway.enabled=true. Default is \"gke-l7-global-external-managed\" for GCP GKE. Enable the Gateway API controller with: gcloud container clusters update <CLUSTER> --gateway-api=standard --region=<REGION>" }}
{{- end }}
{{- if and (empty .Values.gateway.tls.certMap) (empty .Values.gateway.tls.certManagerCerts) (empty .Values.gateway.tls.preSharedCerts) (empty .Values.gateway.tls.secretName) }}
{{- fail "The main Gateway is HTTPS-only and requires a TLS certificate source. Set one of: gateway.tls.certMap (Certificate Manager map, global classes), gateway.tls.certManagerCerts (regional Certificate Manager certificates, gke-l7-rilb and regional classes), gateway.tls.preSharedCerts (Google-managed SSL cert), or gateway.tls.secretName (Kubernetes TLS Secret)." }}
{{- end }}
{{- if empty .Values.config.authFrontendBaseUrl }}
{{- fail "config.authFrontendBaseUrl is required when gateway.enabled=true. It is used as the primary HTTPRoute hostname." }}
{{- end }}
{{- if and .Values.gateway.tls.certMap (regexMatch "rilb|regional" .Values.gateway.className) }}
{{- fail (printf "gateway.tls.certMap works only with global Gateway classes (gke-l7-global-external-managed); gateway.className is %q. Use gateway.tls.certManagerCerts (regional Certificate Manager certificates) or gateway.tls.secretName instead." .Values.gateway.className) }}
{{- end }}
{{- if and .Values.gateway.tls.certManagerCerts (not (regexMatch "rilb|regional" .Values.gateway.className)) }}
{{- fail (printf "gateway.tls.certManagerCerts takes regional Certificate Manager certificates, which only regional Gateway classes (gke-l7-rilb, gke-l7-regional-external-managed) accept; gateway.className is %q. For a global class use gateway.tls.certMap." .Values.gateway.className) }}
{{- end }}
{{- end }}
{{- $langfuse := index .Values "langfuse-stack" }}
{{- if $langfuse.enabled }}
{{- if empty .Values.langfuseProxy.hostname }}
{{- fail "langfuseProxy.hostname is required when langfuse-stack.enabled=true. It is the public host users reach Langfuse on, via the SSO proxy." }}
{{- end }}
{{- $nextauthUrl := $langfuse.langfuse.nextauth.url }}
{{- if empty $nextauthUrl }}
{{- fail "langfuse-stack.langfuse.nextauth.url is required when langfuse-stack.enabled=true. Set it to https://<langfuseProxy.hostname> -- Langfuse builds its OAuth callback from this value." }}
{{- end }}
{{- $proxyHost := .Values.langfuseProxy.hostname | trimPrefix "https://" | trimPrefix "http://" | trimSuffix "/" }}
{{- $nextauthHost := $nextauthUrl | trimPrefix "https://" | trimPrefix "http://" | trimSuffix "/" }}
{{- if ne $proxyHost $nextauthHost }}
{{- fail (printf "langfuse-stack.langfuse.nextauth.url (%s) must point at the same host as langfuseProxy.hostname (%s). A mismatch breaks the NextAuth callback and leaves users stuck in a login redirect loop." $nextauthHost $proxyHost) }}
{{- end }}
{{- /* The shared-account email is defined once via YAML anchor, but a -f override
       replaces values outright and does not carry the anchor -- so re-check that
       the account the proxy signs into is the one Langfuse actually seeds.
       This must fail CLOSED: Helm replaces lists wholesale, so a values file that
       sets langfuse-stack.langfuse.additionalEnv for any reason silently drops all
       the LANGFUSE_INIT_* vars. Then Langfuse never seeds the shared org/project/
       user or the agent's API key pair, and every SSO login dead-ends on
       Langfuse's own sign-in page (the SESSION LIFETIME INVARIANT dead end) while
       tracing silently produces nothing. An empty $seededEmail IS that scenario,
       so it is an error, not a pass. */}}
{{- $seededEmail := "" }}
{{- range (default (list) $langfuse.langfuse.additionalEnv) }}
{{- if eq .name "LANGFUSE_INIT_USER_EMAIL" }}
{{- $seededEmail = .value }}
{{- end }}
{{- end }}
{{- if empty $seededEmail }}
{{- fail "langfuse-stack.langfuse.additionalEnv has no LANGFUSE_INIT_USER_EMAIL entry. Helm replaces lists wholesale, so overriding additionalEnv in a values file drops every LANGFUSE_INIT_* var the chart defines -- Langfuse would never seed the shared account the SSO proxy signs users into, and every login would dead-end on Langfuse's own sign-in page. Re-add all LANGFUSE_INIT_* entries from the chart's default values.yaml alongside your additions." }}
{{- end }}
{{- if ne $seededEmail .Values.langfuseProxy.sharedAccount.email }}
{{- fail (printf "langfuseProxy.sharedAccount.email (%s) must match LANGFUSE_INIT_USER_EMAIL (%s) in langfuse-stack.langfuse.additionalEnv. The proxy would otherwise try to sign in as an account Langfuse never created." .Values.langfuseProxy.sharedAccount.email $seededEmail) }}
{{- end }}
{{- /* Datastore fullnameOverride / release-name consistency check.
       postgresql/redis/s3.fullnameOverride are pinned to a literal
       "helpdesk-langfuse-stack-<component>" prefix (see the comments on each
       in values.yaml) because values.yaml cannot reference .Release.Name --
       Helm never templates values files. Installing under any other release
       name silently breaks nothing at render time; it produces a chart that
       renders fine but points Langfuse at datastore Service names that don't
       exist, which only surfaces later as connection failures inside the
       Langfuse pods. Fail loudly here instead.
       Only checked when that component is actually bundled (.deploy=true).
       ClickHouse is not in this list: it is never bundled (see the deploy=true
       guard below) and its release-name-pinned fields are checked separately. */}}
{{- $datastoreOverrides := dict
      "postgresql" $langfuse.postgresql.fullnameOverride
      "redis"      $langfuse.redis.fullnameOverride
      "s3"         $langfuse.s3.fullnameOverride }}
{{- range $component, $override := $datastoreOverrides }}
{{- if (index $langfuse $component).deploy }}
{{- $suffix := printf "-langfuse-stack-%s" $component }}
{{- if not (hasSuffix $suffix $override) }}
{{- fail (printf "langfuse-stack.%s.fullnameOverride (%s) does not end in %q -- it must match the pattern <releaseName>%s for Langfuse's own hostname helpers to find this Service." $component $override $suffix $suffix) }}
{{- end }}
{{- $expectedRelease := trimSuffix $suffix $override }}
{{- if ne $.Release.Name $expectedRelease }}
{{- fail (printf "This release is named %q, but langfuse-stack.%s.fullnameOverride (%s) is pinned to release %q (values.yaml cannot reference .Release.Name -- see the comment on this value). Either install this chart as release %q, or update postgresql/redis/s3.fullnameOverride under langfuse-stack to all use the %q prefix." $.Release.Name $component $override $expectedRelease $expectedRelease $.Release.Name) }}
{{- end }}
{{- end }}
{{- end }}
{{- /* Langfuse's ClickHouse is ALWAYS the chart's shared instance
       (templates/clickhouse). Bundling an isolated one via
       langfuse-stack.clickhouse.deploy=true is not supported and is rejected
       outright rather than half-working: values.yaml pins
       langfuse-stack.clickhouse.host to the shared Service, and the vendored
       Langfuse chart's hostname helper checks .host BEFORE .deploy, so
       deploy=true would render a second ClickHouse StatefulSet that nothing
       ever connects to while CLICKHOUSE_URL still pointed at the shared one --
       paying for an instance with no consumer. */}}
{{- if $langfuse.clickhouse.deploy }}
{{- fail (print
  "langfuse-stack.clickhouse.deploy=true is not supported. Langfuse uses the chart's shared ClickHouse instance. "
  "langfuse-stack.clickhouse.host is pinned to it, and the Langfuse chart resolves .host before .deploy, "
  "so a bundled instance would be deployed but never connected to. Leave deploy=false and set clickhouse.enabled=true.") }}
{{- end }}
{{- /* The shared instance must actually be deployed. deploy=false only tells
       Langfuse "don't bundle your own ClickHouse" -- it does not itself enable
       the chart's ClickHouse. Without this check, that
       combination renders fine but leaves Langfuse pointed at a
       "helpdesk-clickhouse" host that was never deployed, surfacing only
       later as a runtime crash-loop (confirmed live) instead of a render-time
       error. */}}
{{- if not .Values.clickhouse.enabled }}
{{- fail "langfuse-stack.enabled=true requires the shared ClickHouse instance, but clickhouse.enabled=false. Set clickhouse.enabled=true (and clickhouse.auth.password) -- Langfuse stores every trace, observation and score there." }}
{{- end }}
{{- /* Shared-ClickHouse wiring consistency. Three fields under
       langfuse-stack.clickhouse are literals that must agree with the shared
       instance's own configuration, and a mismatch renders clean and fails
       only at runtime:
       - host / auth.existingSecret are pinned to "<release>-clickhouse" (the
         chart-owned Service), so a non-default release name that
         the operator dutifully fixed for postgresql/redis/s3 (as the guard
         above tells them to) would still leave Langfuse pointed at a
         nonexistent ClickHouse host AND a nonexistent Secret.
       - auth.username must equal clickhouse.auth.username: the Audit Logs
         connection string follows clickhouse.auth.username, so overriding
         that alone leaves Langfuse authenticating as a user that no longer
         exists.
       - database must not collide with the Audit Logs "audit" database that
         shares the instance; both features run their own migrations. */}}
{{- $sharedCh := printf "%s-clickhouse" .Release.Name }}
{{- if ne $langfuse.clickhouse.host $sharedCh }}
{{- fail (printf "langfuse-stack.clickhouse.host (%s) must be %q -- the shared ClickHouse Service is named <release>-clickhouse and this release is %q. values.yaml cannot reference .Release.Name, so set this explicitly when installing under a non-default release name." $langfuse.clickhouse.host $sharedCh .Release.Name) }}
{{- end }}
{{- $chAuthSecret := printf "%s-clickhouse-auth" .Release.Name }}
{{- if ne $langfuse.clickhouse.auth.existingSecret $chAuthSecret }}
{{- fail (printf "langfuse-stack.clickhouse.auth.existingSecret (%s) must be %q -- the shared ClickHouse admin password lives in the chart's own Secret <release>-clickhouse-auth (templates/clickhouse-secret.yaml) and this release is %q." $langfuse.clickhouse.auth.existingSecret $chAuthSecret .Release.Name) }}
{{- end }}
{{- if ne $langfuse.clickhouse.auth.username .Values.clickhouse.auth.username }}
{{- fail (printf "langfuse-stack.clickhouse.auth.username (%s) must equal clickhouse.auth.username (%s). Both authenticate against the same shared instance, whose admin user is created from clickhouse.auth.username; the Audit Logs connection string follows that value, and Langfuse must too." $langfuse.clickhouse.auth.username .Values.clickhouse.auth.username) }}
{{- end }}
{{- if eq $langfuse.clickhouse.database "audit" }}
{{- fail "langfuse-stack.clickhouse.database must not be \"audit\" -- that database belongs to the Audit Logs feature on the same shared instance, and both features run their own migrations against their database. Use a distinct name (default: langfuse)." }}
{{- end }}
{{- if ne $langfuse.clickhouse.database "langfuse" }}
{{- fail (printf (print
  "langfuse-stack.clickhouse.database is %q but the shared instance only pre-creates \"langfuse\" "
  "(templates/clickhouse/configmap.yaml). Langfuse's migrations never CREATE DATABASE, "
  "so a database that is not pre-created fails with ClickHouse error 81. Use the default name.") $langfuse.clickhouse.database) }}
{{- end }}
{{- end }}
{{- /* Node-scheduling isolation check, for every pod a sub-chart renders.
       This chart pins its own pods to the tenant's dedicated nodes through
       .Values.nodeSelector and .Values.global.nodeSelector -- set per release
       by the deploying tooling, not by this chart's defaults (it can't know
       the tenant name). Sub-charts cannot read the parent's top-level
       nodeSelector, only .Values.global. On a shared multi-tenant cluster a
       pod that misses the pin can land on a DIFFERENT tenant's nodes, and
       DuploCloud network-isolates tenants from each other, so that pod can't
       reach cluster DNS or its own dependencies. This has broken a real
       deployment (CrashLoopBackOff with no obvious cause), so fail at render
       time instead.
       The rule: every sub-chart pod that will render must end up with every
       key/value of the release pin (global.nodeSelector with the top-level
       nodeSelector merged over it, i.e. what this chart's own pods get before
       their per-component keys). The check works out the selector each pod
       will actually get rather than looking for set keys, so one rule covers
       every way of missing the pin:
       - only the top-level nodeSelector is set (sub-charts can't see it);
       - an explicit sub-chart map, including `{}`, REPLACES the inherited
         global.nodeSelector instead of adding to it, so a map that lacks a
         pinned key drops that key (full-dump values files carry `{}` on
         every component);
       - postgresql's password-update Job has no nodeSelector setting at all.
       Inheritance comes from tpl-string defaults that render
       global.nodeSelector: in values.yaml for the main clickhouse and mongodb
       pods, in the mongodb fork (15.6.26-duplocloud.1) for its arbiter,
       hidden and backup CronJob, in the nfs-server-provisioner fork
       (1.8.0-duplocloud.1, which also tpl-renders the value; upstream
       does not), and in the langfuse fork
       (1.5.38-duplocloud.3) for its bundled postgresql, valkey (redis) and
       minio (s3), plus a coalesce fallback in langfuse web/worker. A chart
       bump that drops one fails this check rather than silently un-pinning
       those pods.
       With nothing pinned (no global or top-level nodeSelector, e.g. a
       single-tenant cluster) the check is skipped. */}}
{{- $pin := include "duplo-ai-helpdesk.releaseNodeSelector" . | fromYaml }}
{{- if $pin }}
{{- $lf := index .Values "langfuse-stack" }}
{{- $mongo := .Values.mongodb }}
{{- $ch := .Values.clickhouse }}
{{- $nfs := index .Values "nfs-server" }}
{{- $pods := list }}
{{- if $ch.enabled }}
{{- $pods = append $pods (dict "key" "clickhouse.nodeSelector" "value" $ch.nodeSelector "scope" $ch) }}
{{- end }}
{{- if $mongo.enabled }}
{{- $pods = append $pods (dict "key" "mongodb.nodeSelector" "value" $mongo.nodeSelector "scope" $mongo) }}
{{- $replicaset := eq (toString $mongo.architecture) "replicaset" }}
{{- if and $replicaset (dig "arbiter" "enabled" false $mongo) }}
{{- $pods = append $pods (dict "key" "mongodb.arbiter.nodeSelector" "value" (dig "arbiter" "nodeSelector" nil $mongo) "scope" $mongo) }}
{{- end }}
{{- if and $replicaset (dig "hidden" "enabled" false $mongo) }}
{{- $pods = append $pods (dict "key" "mongodb.hidden.nodeSelector" "value" (dig "hidden" "nodeSelector" nil $mongo) "scope" $mongo) }}
{{- end }}
{{- if dig "backup" "enabled" false $mongo }}
{{- $pods = append $pods (dict "key" "mongodb.backup.cronjob.nodeSelector" "value" (dig "backup" "cronjob" "nodeSelector" nil $mongo) "scope" $mongo) }}
{{- end }}
{{- end }}
{{- if $lf.enabled }}
{{- $lfShared := dig "langfuse" "nodeSelector" nil $lf }}
{{- $pods = append $pods (dict "key" "langfuse-stack.langfuse.web.pod.nodeSelector" "coalesce" (list (dig "langfuse" "web" "pod" "nodeSelector" nil $lf) $lfShared)) }}
{{- $pods = append $pods (dict "key" "langfuse-stack.langfuse.worker.pod.nodeSelector" "coalesce" (list (dig "langfuse" "worker" "pod" "nodeSelector" nil $lf) $lfShared)) }}
{{- $pg := $lf.postgresql }}
{{- if $pg.deploy }}
{{- $pods = append $pods (dict "key" "langfuse-stack.postgresql.primary.nodeSelector" "value" (dig "primary" "nodeSelector" nil $pg) "scope" $pg) }}
{{- if eq (toString $pg.architecture) "replication" }}
{{- $pods = append $pods (dict "key" "langfuse-stack.postgresql.readReplicas.nodeSelector" "value" (dig "readReplicas" "nodeSelector" nil $pg) "scope" $pg) }}
{{- end }}
{{- if dig "backup" "enabled" false $pg }}
{{- $pods = append $pods (dict "key" "langfuse-stack.postgresql.backup.cronjob.nodeSelector" "value" (dig "backup" "cronjob" "nodeSelector" nil $pg) "scope" $pg) }}
{{- end }}
{{- if dig "passwordUpdateJob" "enabled" false $pg }}
{{- $pods = append $pods (dict "key" "langfuse-stack.postgresql.passwordUpdateJob" "unpinnable" true "hint" "this Job has no nodeSelector setting, so it cannot be pinned; disable it on a pinned release") }}
{{- end }}
{{- end }}
{{- $redis := $lf.redis }}
{{- if $redis.deploy }}
{{- /* Mirrors valkey's primary/application.yaml: no primary workload with
       primary.replicaCount 0 (unless it is a DaemonSet), or in replication
       mode with sentinel (sentinel itself is rejected by the langfuse chart
       while redis.deploy is true, so that branch is defensive). */}}
{{- $redisReplication := eq (toString $redis.architecture) "replication" }}
{{- $redisSentinel := dig "sentinel" "enabled" false $redis }}
{{- $primaryKind := toString (dig "primary" "kind" "StatefulSet" $redis) }}
{{- $primaryCount := int64 (dig "primary" "replicaCount" 1 $redis) }}
{{- if and (or (eq $primaryKind "DaemonSet") (gt $primaryCount 0)) (or (not $redisReplication) (not $redisSentinel)) }}
{{- $pods = append $pods (dict "key" "langfuse-stack.redis.primary.nodeSelector" "value" (dig "primary" "nodeSelector" nil $redis) "scope" $redis) }}
{{- end }}
{{- if $redisReplication }}
{{- $pods = append $pods (dict "key" "langfuse-stack.redis.replica.nodeSelector" "value" (dig "replica" "nodeSelector" nil $redis) "scope" $redis) }}
{{- end }}
{{- end }}
{{- $s3 := $lf.s3 }}
{{- if $s3.deploy }}
{{- $pods = append $pods (dict "key" "langfuse-stack.s3.nodeSelector" "value" $s3.nodeSelector "scope" $s3) }}
{{- if dig "provisioning" "enabled" false $s3 }}
{{- $pods = append $pods (dict "key" "langfuse-stack.s3.provisioning.nodeSelector" "value" (dig "provisioning" "nodeSelector" nil $s3) "scope" $s3) }}
{{- end }}
{{- end }}
{{- end }}
{{- if $nfs.enabled }}
{{- $pods = append $pods (dict "key" "nfs-server.nodeSelector" "value" $nfs.nodeSelector "scope" $nfs) }}
{{- end }}
{{- $problems := list }}
{{- range $pods }}
{{- $effective := include "duplo-ai-helpdesk.subchartNodeSelector" (list $ .) | fromYaml }}
{{- $missing := list }}
{{- range $key, $value := $pin }}
{{- if or (not (hasKey $effective $key)) (ne (toString (get $effective $key)) (toString $value)) }}
{{- $missing = append $missing (printf "%s: %v" $key $value) }}
{{- end }}
{{- end }}
{{- if $missing }}
{{- $hint := "" }}
{{- if .hint }}{{- $hint = printf " -- %s" .hint }}{{- end }}
{{- $problems = append $problems (printf "%s (missing %s)%s" .key (join ", " $missing) $hint) }}
{{- end }}
{{- end }}
{{- if $problems }}
{{- fail (printf "These sub-chart pods would not get this release's node pinning, so they can schedule onto a different tenant's network-isolated nodes and lose connectivity to their own dependencies:\n  - %s\nSub-charts read only global.nodeSelector, never the top-level nodeSelector, and an explicit sub-chart nodeSelector (including {}) replaces global.nodeSelector instead of adding to it. Set global.nodeSelector to include every pair:\nglobal:\n  nodeSelector:%s\nthen remove the listed sub-chart nodeSelector keys from your values, or make each one repeat every pair. For a key meant only for this chart's own pods, use <component>.nodeSelector instead of the top-level nodeSelector." (join "\n  - " $problems) (toYaml $pin | nindent 4)) }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The nodeSelector for one of this chart's own pods: global.nodeSelector, then
the top-level nodeSelector, then the component's own nodeSelector, each
overriding the one before. Builds a fresh map, so no value is modified in
place, and treats a null at any level as empty. Takes (list $ <component
nodeSelector>) and returns YAML; use it as
  include "duplo-ai-helpdesk.nodeSelector" (list . .Values.backend.nodeSelector) | fromYaml
*/}}
{{- define "duplo-ai-helpdesk.nodeSelector" -}}
{{- $root := index . 0 }}
{{- mergeOverwrite (dict) (default (dict) $root.Values.global.nodeSelector) (default (dict) $root.Values.nodeSelector) (default (dict) (index . 1)) | toYaml }}
{{- end }}

{{/*
The pin every pod in the release must carry: global.nodeSelector with the
top-level nodeSelector merged over it. Takes the root context, returns YAML.
*/}}
{{- define "duplo-ai-helpdesk.releaseNodeSelector" -}}
{{- mergeOverwrite (dict) (default (dict) .Values.global.nodeSelector) (default (dict) .Values.nodeSelector) | toYaml }}
{{- end }}

{{/*
The nodeSelector a sub-chart pod will actually get, as the sub-chart itself
resolves it. Takes (list $ <pod>), where <pod> is an entry from the isolation
check in validateRequired:
- "value": a Bitnami-style value. A string is tpl-rendered the way the
  sub-chart renders it: against "scope", that sub-chart's own values, with
  .Values.global set to the global values it receives. So both the default
  (`toYaml .Values.global.nodeSelector`) and a string that reads the
  sub-chart's own keys (e.g. `toYaml .Values.primary.extraNodeLabels`)
  resolve as they will in the pod. A map is used as is, so it replaces
  global rather than adding to it; anything else pins nothing.
- "coalesce": langfuse web/worker's (pod, shared) values; the fork takes the
  first non-empty of those and global.nodeSelector.
- "unpinnable": the pod has no nodeSelector setting at all.
Returns YAML.
*/}}
{{- define "duplo-ai-helpdesk.subchartNodeSelector" -}}
{{- $root := index . 0 }}
{{- $pod := index . 1 }}
{{- $selector := dict }}
{{- if $pod.unpinnable }}
{{- else if hasKey $pod "coalesce" }}
{{- $value := coalesce (index $pod.coalesce 0) (index $pod.coalesce 1) $root.Values.global.nodeSelector }}
{{- if kindIs "map" $value }}{{- $selector = $value }}{{- end }}
{{- else if kindIs "string" $pod.value }}
{{- $scope := default (dict) $pod.scope }}
{{- $global := mergeOverwrite (deepCopy (default (dict) $scope.global)) (default (dict) $root.Values.global) }}
{{- $values := mergeOverwrite (deepCopy $scope) (dict "global" $global) }}
{{- $selector = tpl $pod.value (dict "Values" $values "Release" $root.Release "Chart" $root.Chart "Capabilities" $root.Capabilities "Template" $root.Template) | fromYaml }}
{{- else if kindIs "map" $pod.value }}
{{- $selector = $pod.value }}
{{- end }}
{{- toYaml (default (dict) $selector) }}
{{- end }}

{{/*
Returns "true" when global.nodeSelector carries every key of the top-level
nodeSelector with the same value, i.e. sub-charts inherit the same pinning as
this chart's own pods. Takes the root context.
Kept as a marker as well: the ai-ops install skill detects a chart with
global.nodeSelector support by grepping templates/ for this
define, so do not rename or remove it.
*/}}
{{- define "duplo-ai-helpdesk.globalCoversNodeSelector" -}}
{{- $global := default (dict) .Values.global.nodeSelector }}
{{- $covered := true }}
{{- range $key, $value := (default (dict) .Values.nodeSelector) }}
{{- if or (not (hasKey $global $key)) (ne (toString (get $global $key)) (toString $value)) }}
{{- $covered = false }}
{{- end }}
{{- end }}
{{- if $covered }}true{{- end }}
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
Shared DHI SSO proxy bits (xterm.proxy and langfuseProxy). The init renderer
accepts URL characters only. PORTAL_HOST is an Origin (no path or trailing
slash). BACKEND_URL is a proxy_pass target and may carry a path. Empty portal
passes the template (CI renders defaults) and stops the pod at the init
container with the value named.

Call with dict key, portal, backend. key is the values path for fail messages
(e.g. "xterm.proxy" or "langfuseProxy").
*/}}
{{- define "duplo-ai-helpdesk.ssoProxy.validateUrls" -}}
{{- $urlRe := "^https?://[A-Za-z0-9._~:/?@%+=&,-]+$" -}}
{{- $originRe := "^https?://[^/?#]+$" -}}
{{- $portalMsg := "%s.portalHost (or config.authFrontendBaseUrl) must be a plain http(s) origin with no path or trailing slash, got %q" -}}
{{- if and .portal (not (regexMatch $originRe .portal)) -}}
{{- fail (printf $portalMsg .key .portal) -}}
{{- end -}}
{{- if not (regexMatch $urlRe .backend) -}}
{{- fail (printf "%s.backendUrl must be a plain http(s) URL, got %q" .key .backend) -}}
{{- end -}}
{{- end }}

{{/* emptyDirs for render output, nginx writable paths, and the auth app /tmp */}}
{{- define "duplo-ai-helpdesk.ssoProxy.volumes" -}}
- name: proxy-rendered
  emptyDir: {}
- name: proxy-nginx-cache
  emptyDir: {}
- name: proxy-nginx-run
  emptyDir: {}
- name: proxy-nginx-tmp
  emptyDir: {}
- name: proxy-app-tmp
  emptyDir: {}
{{- end }}

{{/* nginx container mounts of the shared SSO emptyDirs */}}
{{- define "duplo-ai-helpdesk.ssoProxy.nginxVolumeMounts" -}}
- name: proxy-rendered
  mountPath: /etc/nginx/rendered
  readOnly: true
- name: proxy-nginx-cache
  mountPath: /var/cache/nginx
- name: proxy-nginx-run
  mountPath: /run/nginx
- name: proxy-nginx-tmp
  mountPath: /tmp
{{- end }}

{{/*
proxy-app /duplo_auth exec probe. Auth listens on loopback only, so probes are
exec with the image's python. Call with dict initialDelaySeconds, periodSeconds.
*/}}
{{- define "duplo-ai-helpdesk.ssoProxy.appProbe" -}}
exec:
  command: ["/opt/venv/bin/python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:5000/duplo_auth', timeout=3)"]
initialDelaySeconds: {{ .initialDelaySeconds }}
periodSeconds: {{ .periodSeconds }}
{{- end }}

{{/*
Langfuse SSO proxy selector labels
*/}}
{{- define "duplo-ai-helpdesk.langfuseProxy.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: langfuse-proxy
{{- end }}

{{/*
Portal the Langfuse proxy validates tokens against and sends unauthenticated
browsers to (the proxy's PORTAL_HOST, and the base of LOGIN_REDIRECT_URL).
Required: without it the token check has no endpoint, and the login redirect
would render as a relative /app/external-url-auth path on the Langfuse host
itself, which the gate bounces straight back to -- a redirect loop. Trailing
"/" trimmed so neither the redirect nor the proxy's CORS origin match gets
doubled or mismatched slashes.
*/}}
{{- define "duplo-ai-helpdesk.langfuseProxy.portalHost" -}}
{{- $portal := .Values.langfuseProxy.portalHost | default .Values.config.authFrontendBaseUrl | trimSuffix "/" }}
{{- if empty $portal }}
{{- fail "langfuse-stack.enabled=true requires the portal URL for the Langfuse SSO proxy. Set config.authFrontendBaseUrl or langfuseProxy.portalHost." }}
{{- end }}
{{- $portal }}
{{- end }}

{{/*
Origin permitted to embed Langfuse (the proxy's FRAME_ANCESTORS). Resolved here
in Helm, not left to the image, so an empty value fails at render time instead
of silently producing an invalid `frame-ancestors ;`. Defaults to the helpdesk
portal, which is the only intended embedder.
*/}}
{{- define "duplo-ai-helpdesk.langfuseProxy.frameAncestors" -}}
{{- $origin := .Values.langfuseProxy.embedding.frameAncestors | default .Values.langfuseProxy.portalHost | default .Values.config.authFrontendBaseUrl }}
{{- if empty $origin }}
{{- fail "langfuseProxy.embedding.enabled=true requires an embedding origin. Set langfuseProxy.embedding.frameAncestors, or config.authFrontendBaseUrl / langfuseProxy.portalHost." }}
{{- end }}
{{- $origin }}
{{- end }}

{{/*
Langfuse's own Content-Security-Policy WITHOUT its frame-ancestors directive
(the proxy's BACKEND_CSP). When embedding is enabled the proxy hides Langfuse's
CSP and X-Frame-Options and re-emits this policy plus `frame-ancestors
<FRAME_ANCESTORS>`. A second, permissive CSP header alone would not work: the
browser enforces the INTERSECTION of multiple CSP headers, so Langfuse's
`frame-ancestors 'none'` would still win.

Every other directive is Langfuse's verbatim, so embedding narrows its
clickjacking protection to one trusted embedder without dropping its XSS
protections.

KEEP IN SYNC with the Langfuse dependency in Chart.yaml. Re-capture with
  kubectl exec deploy/<release>-langfuse-proxy -- curl -sD - -o /dev/null http://<release>-langfuse-stack-web:3000/
and drop `frame-ancestors` whenever it is bumped. A stale copy silently blocks
newly-required script/connect sources, which surfaces as a subtly broken
Langfuse UI rather than a clear error.
*/}}
{{- define "duplo-ai-helpdesk.langfuseProxy.backendCsp" -}}
default-src 'self' https://*.langfuse.com https://*.langfuse.dev https://*.posthog.com https://*.sentry.io; script-src 'self' 'unsafe-eval' 'unsafe-inline' https://*.langfuse.com https://*.langfuse.dev https://challenges.cloudflare.com https://*.sentry.io https://static.cloudflareinsights.com https://*.stripe.com https://login.microsoftonline.com https://login.microsoft.com https://*.microsoftonline.com; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com https://login.microsoftonline.com https://login.microsoft.com https://*.microsoftonline.com; img-src 'self' https: blob: data: http://localhost:* https://prod-uk-services-workspac-workspacefilespublicbuck-vs4gjqpqjkh6.s3.amazonaws.com https://prod-uk-services-attachm-attachmentsbucket28b3ccf-uwfssb4vt2us.s3.eu-west-2.amazonaws.com https://i0.wp.com; font-src 'self'; frame-src 'self' https://challenges.cloudflare.com https://*.stripe.com https://login.microsoftonline.com https://login.microsoft.com https://*.microsoftonline.com; worker-src 'self' blob:; object-src 'none'; base-uri 'self'; form-action 'self' https://login.microsoftonline.com https://login.microsoft.com https://*.microsoftonline.com; connect-src 'self' https://*.langfuse.com https://*.langfuse.dev https://*.ingest.us.sentry.io https://*.sentry.io https://chat.uk.plain.com https://*.amazonaws.com https://*.blob.core.windows.net https://storage.googleapis.com https://prod-uk-services-attachm-attachmentsuploadbucket2-1l2e4906o2asm.s3.eu-west-2.amazonaws.com https://login.microsoftonline.com https://login.microsoft.com https://*.microsoftonline.com https://graph.microsoft.com; media-src 'self' https: http://localhost:*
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
Cluster-scoped PV name for an existing Filestore instance (namespaced to avoid clashes across releases).
*/}}
{{- define "duplo-ai-helpdesk.filestore.pvName" -}}
{{- printf "%s-%s-filestore" .Release.Namespace (include "duplo-ai-helpdesk.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Filestore StorageClass name. StorageClasses are cluster-scoped, so default to a release-derived
name to avoid collisions between releases; filestore.storageClass.name overrides it (e.g. a shared class).
*/}}
{{- define "duplo-ai-helpdesk.filestore.storageClassName" -}}
{{- .Values.filestore.storageClass.name | default (printf "%s-%s-filestore" .Release.Namespace (include "duplo-ai-helpdesk.fullname" .) | trunc 63 | trimSuffix "-") }}
{{- end }}

{{/*
Pod securityContext with fsGroup 1001 added when Filestore is enabled, so the app user can write to
the root-owned NFS share. fsGroupChangePolicy OnRootMismatch skips the recursive chown of the whole
volume on every pod start once the root already matches. Values from the component's
podSecurityContext win.
Usage: include "duplo-ai-helpdesk.podSecurityContext" (dict "ctx" . "podSecurityContext" .Values.backend.podSecurityContext)
*/}}
{{- define "duplo-ai-helpdesk.podSecurityContext" -}}
{{- $psc := deepCopy (.podSecurityContext | default dict) }}
{{- if .ctx.Values.filestore.enabled }}
{{- $psc = merge $psc (dict "fsGroup" 1001 "fsGroupChangePolicy" "OnRootMismatch") }}
{{- end }}
{{- toYaml $psc }}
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
    {{- if .allUnavailable }}
    # Only the pod that holds the lease is ever Ready, so the new pods stay unready until the old
    # active one is gone. Anything less than "all may be unavailable" would stall the rollout.
    maxUnavailable: 100%
    {{- else }}
    maxUnavailable: 0
    {{- end }}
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
{{- define "duplo-ai-helpdesk.duploAgent.defaultGracePeriodSeconds" -}}7200{{- end }}

{{/*
Derived app drain budget: terminationGracePeriodSeconds - preStopSleepSeconds - margin.
Context: dict with "component" and "kind" ("shutdown" -> 30s margin for the rest of host
shutdown; "hook" -> 60s, how long the agent/dind preStop hooks may wait for an idle pod
so SIGTERM still precedes the kubelet's SIGKILL; "maxwait" -> 70s, staying under the
shutdown ceiling). The margins are mapped HERE, not at call sites, so validateRequired's
100s floor (= maxwait margin 70 + 30s minimum budget, defined above in this file) cannot
silently drift from them.
validateRequired guarantees the result is positive whenever gracefulDrain is enabled, so
this can never emit a zero/negative budget (which would mean NO drain, silently
inverting the feature).
*/}}
{{- define "duplo-ai-helpdesk.drainBudget" -}}
{{- $margin := index (dict "shutdown" 30 "hook" 60 "maxwait" 70) .kind -}}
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

{{/*
preStop for the duplo-agent container (gracefulDrain.enabled — the caller gates it).
1. Touch the agent's drain marker: /health turns 503, readiness drops, and the Service stops
   sending new turns here (liveness is not probed on a terminating pod).
2. The endpoint-propagation sleep above.
3. Poll the agent's own /health/inflight until busy == 0 — no in-flight turn, no background
   process the turns left running, no container in the dind sidecar — so SIGTERM, and with it
   uvicorn's shutdown, only reaches an idle pod. The dind sidecar's hook (dindDrainPreStop)
   polls the same route, which stays reachable for exactly as long as this hook runs: uvicorn
   closes its listening socket the moment SIGTERM arrives. Bounded by the "hook" drain budget
   (grace - preStop - 60s). Only "connection refused" (the server is gone) or an image without
   the busy field ends the wait early; a slow or erroring route keeps polling, since a 500 is not
   an idle pod and the deadline bounds the wait. Straight to loopback, never via a proxy from
   extraEnv. python3, not curl: the image guarantees python3.
Context: the component dict (.Values.duploAgent).
*/}}
{{- define "duplo-ai-helpdesk.agentDrainPreStop" -}}
lifecycle:
  preStop:
    exec:
      command:
        - /bin/sh
        - -c
        - |
          touch /tmp/cca-draining
          sleep {{ int .preStopSleepSeconds }}
          python3 - <<'PY'
          import json, time, urllib.error, urllib.request
          urllib.request.install_opener(urllib.request.build_opener(urllib.request.ProxyHandler({})))
          deadline = time.monotonic() + {{ include "duplo-ai-helpdesk.drainBudget" (dict "component" . "kind" "hook") }}
          while time.monotonic() < deadline:
              try:
                  with urllib.request.urlopen("http://127.0.0.1:{{ .service.targetPort }}/health/inflight", timeout=10) as r:
                      busy = json.load(r)["busy"]
              except OSError as e:  # URLError, HTTPError, timeouts
                  if isinstance(getattr(e, "reason", e), ConnectionRefusedError):
                      break  # the server is gone: nothing left to wait for
                  time.sleep(2)
                  continue
              except (KeyError, ValueError):
                  break  # an image without the busy field drains on SIGTERM instead
              if not busy:
                  break
              time.sleep(2)
          PY
{{- end }}

{{/*
preStop for the dind sidecar (gracefulDrain.enabled and dind.enabled). The kubelet signals
every container of a terminating pod at the same time, so without this dockerd — and every
container a turn started or left running — would die while the agent is still draining.
Same timeline as the agent's hook: the endpoint-propagation sleep first, then poll. dockerd
gets SIGTERM strictly after the agent's: only once /health/inflight has been unreachable for
three polls in a row — the agent's hook ended and uvicorn closed its listener, or the agent
crashed; one failed poll is not that — and `docker ps -q` is empty, which still holds the
sidecar for containers left running. An idle answer is deliberately NOT a reason to stop:
the agent may still accept a turn that needs docker until its own hook ends. busybox wget,
proxy env cleared for the loopback call; the docker CLI ships in the dind image. Same "hook"
budget as the agent.
Context: the component dict (.Values.duploAgent).
*/}}
{{- define "duplo-ai-helpdesk.dindDrainPreStop" -}}
lifecycle:
  preStop:
    exec:
      command:
        - /bin/sh
        - -c
        - |
          sleep {{ int .preStopSleepSeconds }}
          deadline=$(( $(date +%s) + {{ include "duplo-ai-helpdesk.drainBudget" (dict "component" . "kind" "hook") }} ))
          gone=0
          while [ "$(date +%s)" -lt "$deadline" ]; do
            inflight=$(http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY= wget -qO- -T 10 http://127.0.0.1:{{ .service.targetPort }}/health/inflight 2>/dev/null || true)
            case "$inflight" in
              '') gone=$((gone + 1)) ;;
              *) gone=0 ;;
            esac
            if [ "$gone" -ge 3 ] && [ -z "$(docker ps -q 2>/dev/null)" ]; then break; fi
            sleep 2
          done
{{- end }}

{{/*
The operator-chosen pairing audience, or "" when the chart should generate one.
Precedence: secrets.duploCloudPairingAudience, then an explicit collector.product.auth.audience.
The legacy uniform audience (AiHelpDeskV2-app) and an empty value both count as UNSET: the legacy value
can still arrive from an install's stored values or from release channel files, and must never become
the per-deployment secret.
*/}}
{{- define "duplo-ai-helpdesk.pairingAudienceExplicit" -}}
{{- $legacy := "AiHelpDeskV2-app" -}}
{{- $fromCollector := .Values.collector.product.auth.audience | default "" | toString | trim -}}
{{- if eq $fromCollector $legacy }}{{ $fromCollector = "" }}{{ end -}}
{{- .Values.secrets.duploCloudPairingAudience | default $fromCollector -}}
{{- end }}

{{/*
Name of the chart-managed shared Secret: the home for every value the chart GENERATES (or derives) and that a
workload must still receive when secrets.existingSecret is set. The chart does not render its own Secret in that
case and never writes into the operator's, so a generated value kept there would have to be added by hand on
upgrade (DUPLOAI-4760). This Secret always renders and carries helm.sh/resource-policy: keep.

To add a value: (1) add a key to templates/chart-managed-shared-secrets.yaml using the managedSecretValue helper,
(2) point the consumer's secretKeyRef at managedSecretName. Nothing else; do not use envFrom for it.
Operator-supplied values still belong in secrets.existingSecret, not here.
*/}}
{{- define "duplo-ai-helpdesk.managedSecretName" -}}
{{- printf "%s-chart-managed-shared-secrets" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}

{{/*
Value for one key of the chart-managed shared Secret. Arguments (dict): root (the chart context), key, explicit
(operator-chosen value or ""), fresh (what to generate when nothing exists yet) and legacy (optional list of other
Secret names that may already hold the key from an earlier release).
Precedence: explicit, then the value already stored in the managed Secret, then any legacy Secret, then fresh. An
upgrade therefore never rotates a value that is in use. lookup returns nothing under helm template, so there the
fresh value is always used.
*/}}
{{- define "duplo-ai-helpdesk.managedSecretValue" -}}
{{- if .explicit -}}
{{- .explicit -}}
{{- else -}}
{{- $found := "" -}}
{{- $key := .key -}}
{{- $root := .root -}}
{{- range (prepend (.legacy | default (list)) (include "duplo-ai-helpdesk.managedSecretName" .root)) -}}
{{- if not $found -}}
{{- $found = (lookup "v1" "Secret" $root.Release.Namespace .) | dig "data" $key "" | b64dec -}}
{{- end -}}
{{- end -}}
{{- $found | default .fresh -}}
{{- end -}}
{{- end }}

{{/*
The pairing audience: an explicit value, else one a previous release stored (secrets.existingSecret first, where an
operator applied the manual workaround and which the workloads were reading, then <fullname>-secrets where dev
releases put it), else a fresh
duplo-helpdesk-pairing:<namespace>:<32 chars>.
*/}}
{{- define "duplo-ai-helpdesk.pairingAudience" -}}
{{- $legacy := list (printf "%s-secrets" (include "duplo-ai-helpdesk.fullname" .)) -}}
{{- if .Values.secrets.existingSecret }}{{ $legacy = prepend $legacy .Values.secrets.existingSecret }}{{ end -}}
{{- include "duplo-ai-helpdesk.managedSecretValue" (dict "root" . "key" "DuploCloud__PairingAudience" "explicit" (include "duplo-ai-helpdesk.pairingAudienceExplicit" .) "fresh" (printf "duplo-helpdesk-pairing:%s:%s" .Release.Namespace (randAlphaNum 32)) "legacy" $legacy) -}}
{{- end }}

{{/*
The collector's product instance: an explicit collector.product.instance, else the value already stored in the
chart-managed shared Secret, else a fresh <namespace>-<release>-<8 hex>. Generated once, then persisted (like the
pairing audience). Not sensitive, but it lives in the same Secret so one lookup path serves every generated value.
Changing it splits one deployment into two productInstances on the fleet dashboard, so never recompute it.
Call it from chart-managed-shared-secrets.yaml only: a second call in one render would mint a second fresh value.
*/}}
{{- define "duplo-ai-helpdesk.collectorInstance" -}}
{{- include "duplo-ai-helpdesk.managedSecretValue" (dict "root" . "key" "DuploCloud__CollectorInstance" "explicit" (.Values.collector.product.instance | default "" | toString | trim) "fresh" (printf "%s-%s-%s" .Release.Namespace .Release.Name (uuidv4 | replace "-" "" | trunc 8)) "legacy" (list)) -}}
{{- end }}

{{/*
First-run setup's provisioning token (DUPLOAI-5822): the backend stores it at startup as a 24 h Administrator API token
for the first authSuperUsers email, and the first-run-setup Job seeds the install with it. Must start with dahp_, or the
backend never treats it as an API token. Present only when explicit (secrets.authProvisioningToken) or on a fresh
install that can see the cluster (then generated, or reused from the chart-managed Secret / secrets.existingSecret when
a failed install is retried). Never on upgrade: the backend would otherwise keep the token in its env, and if the
stored token record were ever hard-deleted, the next restart would mint a new 24 h Administrator token. Under helm
template / Argo CD (no lookup) a generated value would change on every render. Empty when none applies.
Call it from chart-managed-shared-secrets.yaml only: a second call in one render would mint a second fresh value.
Everything else uses provisioningTokenPresent.
*/}}
{{- define "duplo-ai-helpdesk.provisioningToken" -}}
{{- $explicit := .Values.secrets.authProvisioningToken | default "" | toString | trim -}}
{{- if $explicit -}}
{{- $explicit -}}
{{- else if include "duplo-ai-helpdesk.provisioningTokenFreshAllowed" . -}}
{{- $legacy := list -}}
{{- if .Values.secrets.existingSecret }}{{ $legacy = list .Values.secrets.existingSecret }}{{ end -}}
{{- include "duplo-ai-helpdesk.managedSecretValue" (dict "root" . "key" "Authentication__ProvisioningToken" "explicit" "" "fresh" (printf "dahp_%s" (randAlphaNum 48)) "legacy" $legacy) -}}
{{- end -}}
{{- end }}

{{/* "true" when a fresh provisioning token may be generated: a fresh install that can see the cluster. */}}
{{- define "duplo-ai-helpdesk.provisioningTokenFreshAllowed" -}}
{{- if and .Values.firstRunSetup.enabled .Release.IsInstall (lookup "v1" "Namespace" "" "kube-system") }}true{{ end -}}
{{- end }}

{{/* "true" when the chart-managed Secret carries a provisioning token in this render. Mirrors provisioningToken without minting one. */}}
{{- define "duplo-ai-helpdesk.provisioningTokenPresent" -}}
{{- if or (.Values.secrets.authProvisioningToken | default "" | toString | trim) (include "duplo-ai-helpdesk.provisioningTokenFreshAllowed" .) }}true{{ end -}}
{{- end }}

{{/* "true" when the first-run setup Job and its ConfigMap render: enabled, and a provisioning token to seed with. */}}
{{- define "duplo-ai-helpdesk.firstRunSetup.enabled" -}}
{{- if and .Values.firstRunSetup.enabled (include "duplo-ai-helpdesk.provisioningTokenPresent" .) }}true{{ end -}}
{{- end }}

{{/* Bedrock region for first-run setup: firstRunSetup.llm.bedrock.region, else config.infraRegion. */}}
{{- define "duplo-ai-helpdesk.firstRunSetup.region" -}}
{{- .Values.firstRunSetup.llm.bedrock.region | default .Values.config.infraRegion | toString | trim -}}
{{- end }}

{{/*
The LLM provider first-run setup seeds: bedrock, azurefoundry, gcpvertex, or "" (none set). More than one fails.
*/}}
{{- define "duplo-ai-helpdesk.firstRunSetup.provider" -}}
{{- $l := .Values.firstRunSetup.llm -}}
{{- $set := list -}}
{{- if ($l.bedrock.iamRoleArn | default "" | toString | trim) }}{{ $set = append $set "bedrock" }}{{ end -}}
{{- if ((($l.azureFoundry | default dict).baseUrl) | default "" | toString | trim) }}{{ $set = append $set "azurefoundry" }}{{ end -}}
{{- if ((($l.gcpVertex | default dict).projectId) | default "" | toString | trim) }}{{ $set = append $set "gcpvertex" }}{{ end -}}
{{- if gt (len $set) 1 }}{{ fail "firstRunSetup.llm: set only one of bedrock, azureFoundry, gcpVertex" }}{{ end -}}
{{- first $set | default "" -}}
{{- end }}

{{/*
firstRunSetup.llm.models as the MODELS_JSON the setup script reads: [{"modelId","displayName"}], first is the default.
Empty models uses the provider's defaults: Bedrock's list, Vertex's list, or the Azure Foundry deployment names.
Bedrock ids get the cross-region inference-profile prefix of the region's family (us-* -> us., eu-* -> eu., ap-* ->
apac., else global.). Only `anthropic.` ids are prefixed, so an id that already carries a prefix is kept as is, and
other providers' ids (e.g. amazon.nova-pro-v1:0) reach Bedrock bare: give those their inference-profile prefix in the
value yourself.
*/}}
{{- define "duplo-ai-helpdesk.firstRunSetup.models" -}}
{{- $provider := include "duplo-ai-helpdesk.firstRunSetup.provider" . -}}
{{- $models := .Values.firstRunSetup.llm.models | default list -}}
{{- if not $models -}}
{{- if eq $provider "gcpvertex" -}}
{{- $models = list (dict "id" "claude-sonnet-5-5" "displayName" "Claude Sonnet 5.5") (dict "id" "claude-opus-5-5" "displayName" "Claude Opus 5.5") (dict "id" "claude-sonnet-5" "displayName" "Claude Sonnet 5") (dict "id" "claude-sonnet-4-6" "displayName" "Claude Sonnet 4.6") (dict "id" "claude-opus-4-8" "displayName" "Claude Opus 4.8") (dict "id" "claude-haiku-4-5@20251001" "displayName" "Claude Haiku 4.5") -}}
{{- else if eq $provider "azurefoundry" -}}
{{- range .Values.firstRunSetup.llm.azureFoundry.deployments }}{{ $models = append $models (dict "id" .name) }}{{ end -}}
{{- else -}}
{{- $models = list (dict "id" "anthropic.claude-sonnet-5-5" "displayName" "Claude Sonnet 5.5") (dict "id" "anthropic.claude-sonnet-5" "displayName" "Claude Sonnet 5") (dict "id" "anthropic.claude-opus-5-5" "displayName" "Claude Opus 5.5") (dict "id" "anthropic.claude-sonnet-4-6" "displayName" "Claude Sonnet 4.6") (dict "id" "anthropic.claude-haiku-4-5-20251001-v1:0" "displayName" "Claude Haiku 4.5") -}}
{{- end -}}
{{- end -}}
{{- $prefix := "" -}}
{{- if eq $provider "bedrock" -}}
{{- $region := include "duplo-ai-helpdesk.firstRunSetup.region" . -}}
{{- $prefix = "global." -}}
{{- if hasPrefix "us-" $region }}{{ $prefix = "us." }}{{ else if hasPrefix "eu-" $region }}{{ $prefix = "eu." }}{{ else if hasPrefix "ap-" $region }}{{ $prefix = "apac." }}{{ end -}}
{{- end -}}
{{- $out := list -}}
{{- range $models -}}
{{- $id := required "firstRunSetup.llm.models[].id is required" .id | toString -}}
{{- $p := ternary $prefix "" (hasPrefix "anthropic." $id) -}}
{{- $out = append $out (dict "modelId" (printf "%s%s" $p $id) "displayName" (.displayName | default $id | toString)) -}}
{{- end -}}
{{- toJson $out -}}
{{- end }}

{{/*
The embedding model first-run setup registers, as JSON, or "" when it registers none: only on Bedrock with the bundled
Qdrant. The default is Cohere Embed v4 through the Bedrock region's inference profile (us. / eu., else global.; there
is no apac. profile for it).
*/}}
{{- define "duplo-ai-helpdesk.firstRunSetup.embedding" -}}
{{- $e := .Values.firstRunSetup.embedding | default dict -}}
{{- if and $e.enabled .Values.qdrant.enabled (eq (include "duplo-ai-helpdesk.firstRunSetup.provider" .) "bedrock") -}}
{{- $id := $e.modelId | default "" | toString | trim -}}
{{- if not $id -}}
{{- $region := include "duplo-ai-helpdesk.firstRunSetup.region" . -}}
{{- $prefix := "global." -}}
{{- if hasPrefix "us-" $region }}{{ $prefix = "us." }}{{ else if hasPrefix "eu-" $region }}{{ $prefix = "eu." }}{{ end -}}
{{- $id = printf "%scohere.embed-v4:0" $prefix -}}
{{- end -}}
{{- toJson (dict "modelId" $id "provider" "bedrock" "dimension" ($e.dimension | default 1536 | int) "displayName" ($e.displayName | default $id | toString)) -}}
{{- end -}}
{{- end }}

{{/*
Authority for service-to-service token validation (JWKS at {Authority}/.well-known/jwks.json): the control plane base URL without trailing slashes.
*/}}
{{- define "duplo-ai-helpdesk.duploCloudAuthority" -}}
{{- regexReplaceAll "/+$" (.Values.collector.controlPlaneUrl | default "" | toString | trim) "" -}}
{{- end }}

{{/*
Qdrant selector labels
*/}}
{{- define "duplo-ai-helpdesk.qdrant.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: qdrant
{{- end }}

{{/* Selector for the chart-owned ClickHouse Service and StatefulSet. */}}
{{- define "duplo-ai-helpdesk.clickhouse.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: clickhouse
{{- end }}

{{/*
Name of the Qdrant Secret to use (existing or chart-managed)
*/}}
{{- define "duplo-ai-helpdesk.qdrant.secretName" -}}
{{- if .Values.qdrant.auth.existingSecret }}
{{- .Values.qdrant.auth.existingSecret }}
{{- else }}
{{- printf "%s-qdrant" (include "duplo-ai-helpdesk.fullname" .) }}
{{- end }}
{{- end }}

{{/*
Key within the Qdrant Secret holding the API key.

The chart-managed Secret always uses a fixed key. auth.existingSecretKey applies ONLY to a
caller-supplied existingSecret: if it also drove the chart-managed Secret, changing it would
make secret.yaml's lookup dig a key that does not exist, regenerate a random key, and silently
rotate the credential the backend's provider record still holds.
*/}}
{{- define "duplo-ai-helpdesk.qdrant.secretKey" -}}
{{- if .Values.qdrant.auth.existingSecret }}
{{- .Values.qdrant.auth.existingSecretKey }}
{{- else }}
{{- "api-key" }}
{{- end }}
{{- end }}

{{/*
Collector RBAC rules. Input: (list $rules $block). $block names the values block in errors. Every emitted rule is rebuilt from apiGroups,
resources and optional resourceNames with the fixed read-only verbs; verbs are never taken from values.
*/}}
{{- define "duplo-ai-helpdesk.collector.rbacRules" -}}
{{- $out := list -}}
{{- $block := index . 1 -}}
{{- range $i, $r := (index . 0) -}}
{{- if not $r.apiGroups -}}
{{- fail (printf "collector.rbac.%s.rules[%d]: apiGroups is required (use [\"\"] for the core group)" $block $i) -}}
{{- end -}}
{{- if not $r.resources -}}
{{- fail (printf "collector.rbac.%s.rules[%d]: resources is required" $block $i) -}}
{{- end -}}
{{- with $r -}}
{{- $rule := dict "apiGroups" .apiGroups "resources" .resources -}}
{{- if .resourceNames -}}
{{- $_ := set $rule "resourceNames" .resourceNames -}}
{{- end -}}
{{- $_ := set $rule "verbs" (list "get" "list" "watch") -}}
{{- $out = append $out $rule -}}
{{- end -}}
{{- end -}}
{{- toYaml $out -}}
{{- end -}}

{{/*
Collector RBAC validation. Refuses a `verbs` key (the chart fixes the verbs), any other key besides
apiGroups, resources and resourceNames (a misspelt key would otherwise be dropped silently, widening the
grant), and resources the collector
must never read: `secrets` (case-insensitive), and any resource containing `*` or `/`, because a wildcard
covers secrets and subresources (pods/log, pods/exec, nodes/proxy, serviceaccounts/token) are not reads of
the object. Only top-level resources are grantable. apiGroups are not restricted. Both blocks are checked,
the cluster block even when cluster.enabled is false.
*/}}
{{- define "duplo-ai-helpdesk.collector.validateRbac" -}}
{{- $blocks := dict "namespaced" .Values.collector.rbac.namespaced "cluster" .Values.collector.rbac.cluster -}}
{{- range $block := list "namespaced" "cluster" -}}
{{- range $i, $rule := (default (list) (get (get $blocks $block) "rules")) -}}
{{- if hasKey $rule "verbs" -}}
{{- fail (printf "collector.rbac.%s.rules[%d]: verbs are not configurable (the chart grants get, list, watch only)" $block $i) -}}
{{- end -}}
{{- range $k := (keys $rule | sortAlpha) -}}
{{- if not (has $k (list "apiGroups" "resources" "resourceNames")) -}}
{{- fail (printf "collector.rbac.%s.rules[%d]: unknown key '%s' (a rule takes apiGroups, resources and resourceNames)" $block $i $k) -}}
{{- end -}}
{{- end -}}
{{- range $r := (default (list) $rule.resources) -}}
{{- $lr := lower (toString $r) -}}
{{- if or (eq $lr "secrets") (contains "*" $lr) (contains "/" $lr) -}}
{{- fail (printf "collector.rbac.%s.rules[%d]: resource '%s' is never granted to the collector" $block $i (toString $r)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Kubernetes source validation. Runs only when collector.product.sources.enabled. Only `kind: kubernetes`
(exact, lower-case: the collector rejects other spellings) is checked: exactly one namespace, and for
in_cluster access that namespace must be the one the collector runs in.
*/}}
{{- define "duplo-ai-helpdesk.collector.validateKubernetesSources" -}}
{{- if .Values.collector.product.sources.enabled -}}
{{- $podNs := "{{env.POD_NAMESPACE}}" -}}
{{- range $src := (default (list) .Values.collector.product.sources.definitions) -}}
{{- if eq (toString (get $src "kind")) "kubernetes" -}}
{{- $params := default (dict) (get $src "params") -}}
{{- $nss := get $params "namespaces" -}}
{{- if and (kindIs "slice" $nss) (gt (len $nss) 1) -}}
{{- fail (printf "kubernetes source '%v': multiple namespaces are not currently supported" $src.name) -}}
{{- end -}}
{{- if or (not (kindIs "slice" $nss)) (ne (len $nss) 1) -}}
{{- fail (printf "kubernetes source '%v': namespaces must have exactly one entry" $src.name) -}}
{{- end -}}
{{- $ns := toString (index $nss 0) -}}
{{- if and (eq (toString (get $params "access")) "in_cluster") (ne $ns $podNs) (ne $ns $.Release.Namespace) -}}
{{- fail (printf "kubernetes source '%v': namespace '%s' is not the release namespace '%s'; in_cluster sources can only read the namespace the collector runs in (use \"%s\")" $src.name $ns $.Release.Namespace $podNs) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Refuses a user-defined source named "audit" while the chart renders its own audit ClickHouse source, so the bootstrap
never holds two sources of that name. A chart without audit ClickHouse leaves the name free.
*/}}
{{- define "duplo-ai-helpdesk.collector.validateAuditSource" -}}
{{- if and .Values.collector.product.sources.enabled (eq (include "duplo-ai-helpdesk.auditClickHouseEnabled" .) "true") -}}
{{- range $src := (default (list) .Values.collector.product.sources.definitions) -}}
{{- if eq (toString (get $src "name")) "audit" -}}
{{- fail "collector.product.sources.definitions: the source name 'audit' is reserved for the chart's audit ClickHouse source; rename yours, or remove it to use the chart's" -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Refuses a collector RBAC grant that would bind to the namespace's default ServiceAccount. Included wherever a
Role or ClusterRole (and so its binding) renders. A collector with no rules may keep running as default.
*/}}
{{- define "duplo-ai-helpdesk.collector.validateRbacSubject" -}}
{{- $rbac := .Values.collector.rbac -}}
{{- if and (eq (include "duplo-ai-helpdesk.collector.serviceAccountName" .) "default") (or $rbac.namespaced.rules (and $rbac.cluster.enabled $rbac.cluster.rules)) -}}
{{- fail "collector.serviceAccount.name is required when collector.serviceAccount.create=false and collector.rbac rules are set, so the collector's grant never reaches pods running as the namespace's default ServiceAccount" -}}
{{- end -}}
{{- end }}

{{/*
"true" when this install can run more than one backend pod: a fixed replica count above one, or the HPA.
*/}}
{{- define "duplo-ai-helpdesk.backend.multiReplica" -}}
{{- if or .Values.backend.hpa.enabled (gt (int .Values.backend.replicaCount) 1) -}}true{{- end -}}
{{- end }}

{{/*
"true" when the backend must run lease-gated (HighAvailability__Enabled): exactly one backend serves and the
others stand by. That is the case for an active/standby pair across clusters (backend.activeStandby.enabled), and
whenever one install runs more than one backend pod, since two serving backends would share one database and
one file store.
*/}}
{{- define "duplo-ai-helpdesk.backend.leaseGated" -}}
{{- if or .Values.backend.activeStandby.enabled (include "duplo-ai-helpdesk.backend.multiReplica" .) -}}true{{- end -}}
{{- end }}

{{/*
Path an external load balancer checks to decide whether to send users to a backend pod.
A lease-gated backend answers 200 on /readyz only while it is the active one; a standby answers 503 there
and 200 on /healthz, so /healthz would keep the standby in rotation.
*/}}
{{- define "duplo-ai-helpdesk.backend.loadBalancerHealthPath" -}}
{{- if include "duplo-ai-helpdesk.backend.leaseGated" . -}}/readyz{{- else -}}/healthz{{- end -}}
{{- end }}

{{/*
The backend pod's readiness probe. With one pod per install it is the configured probe (/healthz), so a standby in
the second cluster is Ready and rollouts and `helm --wait` complete there. With several pods in one install the
Service has to send in-cluster calls to the active pod only, so readiness moves to /readyz. Its timeout is raised
above the 3 s the backend allows its own database check.
*/}}
{{- define "duplo-ai-helpdesk.backend.readinessProbe" -}}
{{- $probe := deepCopy .Values.backend.readinessProbe -}}
{{- if and (include "duplo-ai-helpdesk.backend.multiReplica" .) $probe.httpGet -}}
{{- $_ := set $probe.httpGet "path" "/readyz" -}}
{{- if not $probe.timeoutSeconds }}{{- $_ := set $probe "timeoutSeconds" 4 -}}{{- end -}}
{{- end -}}
{{- toYaml $probe -}}
{{- end }}

{{/*
priorityClassName for a pod: the component's own value, else global.priorityClassName, else none.
A component's value wins, so one component can run at a different priority from the rest.
Usage: include "duplo-ai-helpdesk.priorityClassName" (list $ .Values.backend.priorityClassName)
*/}}
{{- define "duplo-ai-helpdesk.priorityClassName" -}}
{{- $root := index . 0 -}}
{{- index . 1 | default (($root.Values.global).priorityClassName) | default "" -}}
{{- end }}
