#!/usr/bin/env bash
# Renders the chart with helm and asserts on the rendered objects, so a values or template
# regression fails in CI instead of in a customer cluster. Uses `helm template --show-only`
# plus plain grep on purpose: no yq/PyYAML dependency, so it runs anywhere helm does.
#
# Usage: ./scripts/test-templates.sh
set -euo pipefail

CHART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Same placeholders the CI lint/template steps use, so required values don't fail the render.
BASE_ARGS=(
  --set secrets.existingSecret=ci-placeholder-secret
  --set backend.persistence.storageClass=standard
)

# The image the mongodump CronJob must default to. Multi-arch (linux/amd64 + linux/arm64),
# unlike the Bitnami sub-chart image, which is amd64-only and cannot be pulled on Graviton nodes.
BACKUP_IMAGE_DEFAULT="quay.io/duplocloud/mongodb:7.0.14-p1"
# The image the mongodb sub-chart itself is pinned to. The backup fix must not move this.
MONGODB_IMAGE_PINNED="quay.io/duplocloud/mongodb:7.0.14-debian-12-r3-p1"

BACKUP_CRONJOB=templates/mongodb-backup/cronjob.yaml
MONGODB_WORKLOAD=charts/mongodb/templates/standalone/dep-sts.yaml

RENDER_DIR="$(mktemp -d)"
trap 'rm -rf "$RENDER_DIR"' EXIT

failures=0

# render <name> <template> [extra helm --set args...] — writes $RENDER_DIR/<name>.yaml.
# Called as its own command so `set -e` aborts on a render failure; inside a $(...) the
# non-zero exit would be swallowed and show up as a confusing empty assertion instead.
render() {
  local name="$1" template="$2"
  shift 2
  helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$template" "$@" \
    > "$RENDER_DIR/$name.yaml"
}

# unique_images <name> — comma-joined set of distinct `image:` values in a render
unique_images() {
  sed -n 's/^[[:space:]]*image:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | sort -u | paste -sd, -
}

pass() { printf '  ok    %s\n' "$1"; }
fail() {
  printf '  FAIL  %s\n' "$1"
  shift
  printf '        %s\n' "$@"
  failures=$((failures + 1))
}

# assert_images <label> <expected> <name> — the render's only image is <expected>
assert_images() {
  local label="$1" expected="$2" actual
  actual="$(unique_images "$3")"
  if [ "$actual" = "$expected" ]; then
    pass "$label"
  else
    fail "$label" "expected: $expected" "actual:   $actual"
  fi
}

# assert_uses <label> <image> <name> — <image> appears among the render's images.
# Deliberately not exact equality: the sub-chart may legitimately add an init container
# with a different image, and that shouldn't fail an assertion about mongod's own image.
assert_uses() {
  local label="$1" image="$2" actual
  actual="$(unique_images "$3")"
  case ",$actual," in
    *",$image,"*) pass "$label" ;;
    *) fail "$label" "expected to include: $image" "images found:        $actual" ;;
  esac
}

# assert_not_uses <label> <image> <name> — <image> appears nowhere in the render's images
assert_not_uses() {
  local label="$1" image="$2" actual
  actual="$(unique_images "$3")"
  case ",$actual," in
    *",$image,"*) fail "$label" "must not include: $image" "images found:     $actual" ;;
    *) pass "$label" ;;
  esac
}

echo "mongodump backup image"

render backup-default "$BACKUP_CRONJOB"
assert_images "defaults to the multi-arch image" "$BACKUP_IMAGE_DEFAULT" backup-default

render backup-override "$BACKUP_CRONJOB" --set mongodbBackup.image.tag=7.0.20
assert_images "honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" backup-override

render backup-inherit "$BACKUP_CRONJOB" \
  --set mongodbBackup.image=null \
  --set mongodb.image.registry=example.test \
  --set mongodb.image.repository=custom/mongodb \
  --set mongodb.image.tag=1.2.3
assert_images "falls back to mongodb.image when mongodbBackup.image is unset" \
  "example.test/custom/mongodb:1.2.3" backup-inherit

render mongodb-default "$MONGODB_WORKLOAD"
assert_uses "leaves the mongodb sub-chart image alone" "$MONGODB_IMAGE_PINNED" mongodb-default
assert_not_uses "does not leak the backup image into mongod" \
  "$BACKUP_IMAGE_DEFAULT" mongodb-default

render backup-null "$BACKUP_CRONJOB" --set mongodbBackup.image=null
assert_images "image=null falls back to the pinned sub-chart image" "$MONGODB_IMAGE_PINNED" backup-null

render subchart-backup charts/mongodb/templates/backup/cronjob.yaml --set mongodb.backup.enabled=true
assert_images "the sub-chart's own mongodump CronJob runs the pinned image" "$MONGODB_IMAGE_PINNED" subchart-backup

# mongodb.selfHosted (added later, PR #28) gives the backup container its own provider
# default. mongodbBackup.image must still win there, and `image: null` must fall back to
# THAT provider's image rather than to mongodb.image — otherwise enabling selfHosted
# would silently re-pin the backup to whatever the Bitnami coords happen to be.
SELF_HOSTED=(
  --set mongodb.enabled=false
  --set mongodb.selfHosted.enabled=true
  # selfHosted templates `required` these, and that fires before anything we assert on.
  --set mongodb.auth.rootUser=test-user
  --set mongodb.auth.rootPassword=test-password
)

render selfhosted-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}"
assert_images "selfHosted: still defaults to the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" selfhosted-default

render selfhosted-override "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" --set mongodbBackup.image.tag=7.0.20
assert_images "selfHosted: honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" selfhosted-override

render selfhosted-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodbBackup.image=null \
  --set mongodb.selfHosted.image.repository=example.test/selfhosted-mongo \
  --set mongodb.selfHosted.image.tag=9.9.9
assert_images "selfHosted: image=null inherits the selfHosted provider image" \
  "example.test/selfhosted-mongo:9.9.9" selfhosted-inherit

echo
echo "tenant nodeSelector inheritance (DUPLOAI-4477)"

# Sub-charts cannot read the parent's top-level nodeSelector, only global. global.nodeSelector
# must reach every workload -- the sub-charts (ClickHouse, MongoDB, Langfuse web/worker and its
# postgresql/redis/s3) included -- or those pods can land on another tenant's isolated nodes.
# Released as "helpdesk": the langfuse-stack fullnameOverrides are pinned to that release name.
TENANT_SELECTOR="tenantname: duploservices-t1"
LANGFUSE=(
  --set clickhouse.enabled=true
  --set langfuse-stack.enabled=true
  --set langfuseProxy.hostname=langfuse.example.test
  --set langfuseProxy.portalHost=https://portal.example.test
  --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test
)

# render_all <name> [extra helm args...] — full render unless the extra args add --show-only.
# Helm's stderr is kept: on a failed render it is printed (minus the known, harmless coalesce
# warning about s3.nodeSelector) before `set -e` aborts, so the cause is never silent.
render_all() {
  local name="$1"
  shift
  if ! helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LANGFUSE[@]}" "$@" \
    > "$RENDER_DIR/$name.yaml" 2> "$RENDER_DIR/$name.err"; then
    grep -v 'coalesce.go' "$RENDER_DIR/$name.err" >&2 || true
    return 1
  fi
}

render_all pinned-global --set global.nodeSelector.tenantname=duploservices-t1
workloads="$(grep -cE '^kind: (Deployment|StatefulSet|Job|CronJob)$' "$RENDER_DIR/pinned-global.yaml" || true)"
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-global.yaml" || true)"
if [ "$workloads" -gt 0 ] && [ "$pinned" = "$workloads" ]; then
  pass "global.nodeSelector reaches all $workloads workloads, sub-charts included"
else
  fail "global.nodeSelector reaches every workload" \
    "workloads: $workloads" "pinned:    $pinned"
fi

render_all unpinned
if grep -q "tenantname:" "$RENDER_DIR/unpinned.yaml"; then
  fail "no nodeSelector set leaves every workload unpinned" "found a tenantname selector"
else
  pass "no nodeSelector set leaves every workload unpinned"
fi

# expect_unpinned <description> <expected problem line> [extra helm --set args...]
# The isolation check must fail the render AND name the pod that misses the pin. Asserting on the
# message keeps an unrelated error (a typo in the flags) from passing as the check firing.
expect_unpinned() {
  local desc="$1" needle="$2"
  shift 2
  local out
  if out="$(helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LANGFUSE[@]}" "$@" 2>&1)"; then
    fail "$desc" "render succeeded"
  elif grep -q "would not get this release's node pinning" <<<"$out" && grep -qF -- "$needle" <<<"$out"; then
    pass "$desc"
  else
    fail "$desc" "expected: $needle" "got: $(grep -v coalesce <<<"$out" | head -3)"
  fi
}

# Sub-charts cannot read the top-level nodeSelector: setting only that pins this chart's pods and
# leaves every sub-chart free, MongoDB included (it is enabled by default).
expect_unpinned "top-level-only nodeSelector fails the render" \
  "mongodb.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1
expect_unpinned "top-level-only nodeSelector names the Langfuse pods too" \
  "langfuse-stack.postgresql.primary.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1

# A non-empty global.nodeSelector that lacks a top-level key would pin this chart's own pods
# to the tenant but leave every sub-chart free -- the check must still fire.
expect_unpinned "global.nodeSelector missing a top-level key fails the render" \
  "clickhouse.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1 --set global.nodeSelector.os=linux

render_all pinned-both --set nodeSelector.tenantname=duploservices-t1 \
  --set global.nodeSelector.tenantname=duploservices-t1
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-both.yaml" || true)"
if [ "$pinned" = "$workloads" ]; then
  pass "top-level and global carrying the same keys renders every workload pinned"
else
  fail "top-level and global carrying the same keys renders every workload pinned" \
    "workloads: $workloads" "pinned:    $pinned"
fi

# An explicit sub-chart nodeSelector REPLACES the default that renders global.nodeSelector, it does
# not add to it. `{}` (full-dump values files carry one on every component) and a custom map that
# lacks the tenant key both drop the pin, so both must fail loudly.
expect_unpinned "an explicit empty sub-chart nodeSelector under global.nodeSelector fails the render" \
  "langfuse-stack.s3.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set-json 'clickhouse.nodeSelector={}' --set-json 'langfuse-stack.s3.nodeSelector={}'
expect_unpinned "a custom clickhouse nodeSelector without the global pairs fails the render" \
  "clickhouse.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set 'clickhouse.nodeSelector.kubernetes\.io/os=linux'
expect_unpinned "a custom langfuse web nodeSelector without the global pairs fails the render" \
  "langfuse-stack.langfuse.web.pod.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set 'langfuse-stack.langfuse.web.pod.nodeSelector.kubernetes\.io/os=linux'
expect_unpinned "a custom mongodb arbiter nodeSelector without the global pairs fails the render" \
  "mongodb.arbiter.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set mongodb.architecture=replicaset \
  --set mongodb.arbiter.nodeSelector.a=b
render_all pinned-custom-repeat --set global.nodeSelector.tenantname=duploservices-t1 \
  --set 'clickhouse.nodeSelector.kubernetes\.io/os=linux' --set clickhouse.nodeSelector.tenantname=duploservices-t1
pass "a custom sub-chart nodeSelector that repeats the global pairs renders"

# nfs-server inherits global.nodeSelector through the 1.8.0-duplocloud.1 fork (upstream passes
# nodeSelector through toYaml only), so a release pinned through global renders with no nfs key.
render_all pinned-nfs --set global.nodeSelector.tenantname=duploservices-t1 \
  --set nfs-server.enabled=true --set backend.persistence.storageClass=
if awk '/^kind: StatefulSet$/{k=1} /^  name: helpdesk-nfs-server$/{if(k)f=1} f&&/tenantname: duploservices-t1/{print; exit} /^---/{k=0;f=0}' \
  "$RENDER_DIR/pinned-nfs.yaml" | grep -q .; then
  pass "nfs-server inherits global.nodeSelector with no nfs-server.nodeSelector set"
else
  fail "nfs-server inherits global.nodeSelector with no nfs-server.nodeSelector set" "helpdesk-nfs-server is not pinned"
fi
expect_unpinned "a custom nfs-server nodeSelector without the global pairs fails the render" \
  "nfs-server.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set nfs-server.enabled=true --set backend.persistence.storageClass= --set nfs-server.nodeSelector.a=b

# Pods that cannot inherit global.nodeSelector: the check asks for an explicit selector instead.
expect_unpinned "ClickHouse Keeper without its own nodeSelector fails a pinned render" \
  "clickhouse.keeper.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set clickhouse.keeper.enabled=true
expect_unpinned "postgresql's password-update Job fails a pinned render" \
  "langfuse-stack.postgresql.passwordUpdateJob (missing tenantname: duploservices-t1) -- this Job has no nodeSelector setting" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set langfuse-stack.postgresql.passwordUpdateJob.enabled=true

# Only pods that render are checked: with primary.replicaCount 0 valkey renders no primary, so its
# (full-dump) empty selector must not fail the render.
render_all pinned-no-redis-primary --set global.nodeSelector.tenantname=duploservices-t1 \
  --set langfuse-stack.redis.primary.replicaCount=0 --set-json 'langfuse-stack.redis.primary.nodeSelector={}'
pass "a sub-chart pod that does not render (redis primary, replicaCount 0) is not checked"

# A templated sub-chart selector is checked the way the sub-chart renders it: against its own values.
SUBCHART_TPL_VALUES="$RENDER_DIR/subchart-tpl-values.yaml"
cat > "$SUBCHART_TPL_VALUES" <<'VALUES'
langfuse-stack:
  postgresql:
    primary:
      nodeSelector: '{{ toYaml .Values.primary.extraNodeLabels }}'
      extraNodeLabels:
        tenantname: duploservices-t1
VALUES
render_all pinned-subchart-tpl --set global.nodeSelector.tenantname=duploservices-t1 -f "$SUBCHART_TPL_VALUES"
pass "a templated sub-chart nodeSelector that reads the sub-chart's own values renders"
expect_unpinned "a templated sub-chart nodeSelector that resolves to the wrong tenant fails the render" \
  "langfuse-stack.postgresql.primary.nodeSelector (missing tenantname: duploservices-t2)" \
  --set global.nodeSelector.tenantname=duploservices-t2 -f "$SUBCHART_TPL_VALUES"

render_all unpinned-explicit-empty --set-json 'clickhouse.nodeSelector={}' \
  --set-json 'langfuse-stack.s3.nodeSelector={}'
pass "explicit empty sub-chart nodeSelectors still render when nothing is pinned"

# Every optional pod the sub-charts can render, not just the default topology: replica-set MongoDB
# with arbiter, hidden member and backup CronJob; Keeper; postgresql read replicas and backup
# CronJob; valkey replicas; minio provisioning; nfs-server. global.nodeSelector must reach each
# one, so a pod added by a future sub-chart bump without the default fails here.
render_all pinned-full-topology --set global.nodeSelector.tenantname=duploservices-t1 \
  --set backend.persistence.storageClass= --set nfs-server.enabled=true \
  --set mongodb.architecture=replicaset --set mongodb.hidden.enabled=true --set mongodb.backup.enabled=true \
  --set clickhouse.keeper.enabled=true --set clickhouse.keeper.nodeSelector.tenantname=duploservices-t1 \
  --set langfuse-stack.postgresql.architecture=replication --set langfuse-stack.postgresql.backup.enabled=true \
  --set langfuse-stack.redis.architecture=replication --set langfuse-stack.s3.provisioning.enabled=true
full="$(grep -cE '^kind: (Deployment|StatefulSet|Job|CronJob)$' "$RENDER_DIR/pinned-full-topology.yaml" || true)"
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-full-topology.yaml" || true)"
missing=""
for name in mongodb-arbiter mongodb-hidden mongodb-mongodump clickhouse-keeper langfuse-stack-postgresql-read \
  langfuse-stack-postgresql-primary-pgdumpall langfuse-stack-redis-replicas langfuse-stack-s3-provisioning nfs-server; do
  grep -q "^  name: helpdesk-$name$" "$RENDER_DIR/pinned-full-topology.yaml" || missing="$missing $name"
done
if [ -n "$missing" ]; then
  fail "the full-topology render contains every optional pod" "not rendered:$missing"
elif [ "$full" -gt "$workloads" ] && [ "$pinned" = "$full" ]; then
  pass "global.nodeSelector reaches all $full workloads of the full topology, optional pods included"
else
  fail "global.nodeSelector reaches every workload of the full topology" \
    "workloads: $full" "pinned:    $pinned"
fi

# A null global.nodeSelector (`--set global.nodeSelector=null`, or `nodeSelector: ~`) is "nothing
# pinned", not a type error in every template.
render_all null-global --set global.nodeSelector=null
pass "a null global.nodeSelector renders"

echo
echo "Langfuse session search gate (DUPLOAI-4514)"

# Only Langfuse creates the traces/observations tables session search reads. With the bundled
# ClickHouse on for Audit Trail but no Langfuse, the backend used to get Enabled=true plus a
# connection string to the empty "langfuse" database, and the Sessions page returned 500.
# BASE_ARGS already sets secrets.existingSecret, which on its own also used to flip Enabled on.
# assert_contains / assert_lacks <label> <name> <fixed string>
assert_contains() {
  if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "expected to find: $3"; fi
}
assert_lacks() {
  if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "must not contain: $3"; else pass "$1"; fi
}

CLICKHOUSE_ONLY=(--set clickhouse.enabled=true)
render lf-off-cm templates/configmap.yaml "${CLICKHOUSE_ONLY[@]}"
render lf-off-chsecret templates/clickhouse-secret.yaml "${CLICKHOUSE_ONLY[@]}"
render lf-off-backend templates/backend/deployment.yaml "${CLICKHOUSE_ONLY[@]}"
assert_contains "ClickHouse without Langfuse: session search is disabled" lf-off-cm \
  'Langfuse__ClickHouse__Enabled: "false"'
assert_lacks "ClickHouse without Langfuse: no Langfuse connection string in the ClickHouse Secret" \
  lf-off-chsecret "Langfuse__ClickHouse__ConnectionString"
assert_contains "ClickHouse without Langfuse: the audit connection string is still there" \
  lf-off-chsecret "Audit__ClickHouse__ConnectionString"
assert_lacks "ClickHouse without Langfuse: the backend gets no Langfuse connection string" \
  lf-off-backend "Langfuse__ClickHouse__ConnectionString"

render_all lf-on-cm --show-only templates/configmap.yaml
render_all lf-on-chsecret --show-only templates/clickhouse-secret.yaml
render_all lf-on-backend --show-only templates/backend/deployment.yaml
assert_contains "Langfuse enabled: session search is enabled" lf-on-cm \
  'Langfuse__ClickHouse__Enabled: "true"'
assert_contains "Langfuse enabled: the ClickHouse Secret carries the Langfuse connection string" \
  lf-on-chsecret "Langfuse__ClickHouse__ConnectionString"
assert_contains "Langfuse enabled: the backend reads it from the ClickHouse Secret" \
  lf-on-backend "key: Langfuse__ClickHouse__ConnectionString"

# The removed external-Langfuse value must fail loudly, not be silently ignored. An explicit ''
# (values files that carry every chart key) must still render.
removed_msg="secrets.langfuseClickHouseConnectionString has been removed"
if out="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" \
  --set secrets.langfuseClickHouseConnectionString="Host=external;Database=langfuse" 2>&1)"; then
  fail "a set secrets.langfuseClickHouseConnectionString fails the render" "render succeeded"
elif grep -qF -- "$removed_msg" <<<"$out"; then
  pass "a set secrets.langfuseClickHouseConnectionString fails the render"
else
  fail "a set secrets.langfuseClickHouseConnectionString fails the render" \
    "expected: $removed_msg" "got: $(grep -v coalesce <<<"$out" | head -3)"
fi
render lf-removed-empty templates/configmap.yaml --set-string secrets.langfuseClickHouseConnectionString=
pass "an empty secrets.langfuseClickHouseConnectionString still renders"

# ---- Pairing audience, deny list and authority (DUPLOAI-4018) ----
# lookup returns nothing under `helm template`, so the generated random part is never asserted:
# only its shape (prefix, namespace, 32 chars) is.
echo
echo "pairing audience"

COLLECTOR_ARGS=(
  --set collector.enabled=true
  --set collector.product.instance=ci-instance
  --set collector.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/ci
  --set secrets.licensingToken=ci
)

# secret_audience <name> — decoded DuploCloud__PairingAudience from a rendered Secret
secret_audience() {
  sed -n 's/^[[:space:]]*DuploCloud__PairingAudience:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | base64 -d
}

# assert_eq <label> <expected> <actual>
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2" "actual:   $3"; fi
}

# assert_match <label> <extended regex> <actual>
assert_match() {
  if printf '%s' "$3" | grep -Eq "$2"; then pass "$1"; else fail "$1" "expected to match: $2" "actual: $3"; fi
}

# Secret rendering needs no existingSecret, so build args without BASE_ARGS' placeholder.
render_secret() {
  local name="$1"
  shift
  helm template test "$CHART_DIR" --namespace default --set backend.persistence.storageClass=standard \
    --set secrets.licensingToken=ci --show-only templates/secret.yaml "$@" > "$RENDER_DIR/$name.yaml"
}

render_secret aud-default
assert_match "generates duplo-helpdesk-pairing:<namespace>:<32 chars> by default" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-default)"
assert_match "generated audience fits the control plane audience pattern" \
  '^[A-Za-z0-9._:/-]{1,200}$' "$(secret_audience aud-default)"

render_secret aud-ns -n my-ns
assert_match "uses the release namespace in the audience" \
  '^duplo-helpdesk-pairing:my-ns:[A-Za-z0-9]{32}$' "$(secret_audience aud-ns)"

render_secret aud-legacy --set collector.product.auth.audience=AiHelpDeskV2-app
assert_match "legacy AiHelpDeskV2-app is treated as unset (generates)" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-legacy)"

render_secret aud-empty --set collector.product.auth.audience=
assert_match "empty collector audience is treated as unset (generates)" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-empty)"

render_secret aud-explicit-collector --set collector.product.auth.audience=custom:tenant-a
assert_eq "honors an explicit non-legacy collector.product.auth.audience" \
  "custom:tenant-a" "$(secret_audience aud-explicit-collector)"

render_secret aud-explicit-secret --set secrets.duploCloudPairingAudience=explicit:value \
  --set collector.product.auth.audience=custom:tenant-a
assert_eq "secrets.duploCloudPairingAudience overrides everything" \
  "explicit:value" "$(secret_audience aud-explicit-secret)"

helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/secret.yaml \
  > "$RENDER_DIR/aud-existing.yaml" 2>&1 || true
if grep -q 'DuploCloud__PairingAudience' "$RENDER_DIR/aud-existing.yaml"; then
  fail "secrets.existingSecret renders no Secret and generates nothing"
else
  pass "secrets.existingSecret renders no Secret and generates nothing"
fi

# existing-secret validation uses lookup, which is empty under helm template: it must not fail the render.
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" >/dev/null 2>&1; then
  pass "existingSecret validation is skipped under helm template (no lookup data)"
else
  fail "existingSecret validation is skipped under helm template (no lookup data)"
fi

render collector-cm templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}"
if grep -Fq 'audience: "{{env.HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE}}"' "$RENDER_DIR/collector-cm.yaml"; then
  pass "collector bootstrap renders the env template for the audience"
else
  fail "collector bootstrap renders the env template for the audience"
fi

render collector-cm-legacy templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}" \
  --set collector.product.auth.audience=AiHelpDeskV2-app
if grep -Fq 'AiHelpDeskV2-app' "$RENDER_DIR/collector-cm-legacy.yaml"; then
  fail "legacy audience never reaches the collector bootstrap"
else
  pass "legacy audience never reaches the collector bootstrap"
fi

render collector-dep templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}"
if tr -d ' \n' < "$RENDER_DIR/collector-dep.yaml" | grep -Fq 'name:HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCEvalueFrom:secretKeyRef:name:ci-placeholder-secretkey:DuploCloud__PairingAudience'; then
  pass "collector deployment reads HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE from the Secret key"
else
  fail "collector deployment reads HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE from the Secret key"
fi

echo "collector credentials"

# cred_cm / cred_dep <name> [extra helm args...] — the collector bootstrap ConfigMap / Deployment
cred_cm() { local name="$1"; shift; render "$name" templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}" "$@"; }
cred_dep() { local name="$1"; shift; render "$name" templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" "$@"; }
# assert_has / assert_lacks <label> <name> <fixed string> — the rendered file does / does not contain it
assert_has() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "missing: $3"; fi; }
assert_lacks() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "unexpected: $3"; else pass "$1"; fi; }
# assert_render_fails <label> <expected message fragment> [extra helm args...]
assert_render_fails() {
  local label="$1" fragment="$2" output
  shift 2
  if output="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${COLLECTOR_ARGS[@]}" "$@" 2>&1)"; then
    fail "$label" "render succeeded, expected a failure"
  elif printf '%s' "$output" | grep -Fq -- "$fragment"; then
    pass "$label"
  else
    fail "$label" "failure did not mention: $fragment"
  fi
}

# Credentials are declared the way the bootstrap config does, so they go in through a values file.
CRED_VALUES="$RENDER_DIR/credentials-values.yaml"
cat > "$CRED_VALUES" <<'YAML'
collector:
  auth:
    enabled: true
    credentials:
      - type: license
        token: "{{env.COLLECTOR_LICENSE_TOKEN}}"
      - type: cloud
        mode: auto
YAML
FILE_VALUES="$RENDER_DIR/credentials-file-values.yaml"
cat > "$FILE_VALUES" <<'YAML'
collector:
  auth:
    enabled: true
    credentials:
      - type: license
        tokenFile: /var/run/secrets/duplo/license/token
  extraVolumes:
    - name: license-token
      secret:
        secretName: my-license
  extraVolumeMounts:
    - name: license-token
      mountPath: /var/run/secrets/duplo/license
      readOnly: true
YAML

cred_cm cred-default
assert_lacks "collector.auth is off by default: the bootstrap has no credentials block" cred-default 'credentials:'
cred_dep cred-default-dep
assert_lacks "by default the collector deployment mounts no extra volume" cred-default-dep 'license-token'

cred_cm cred-off -f "$CRED_VALUES" --set collector.auth.enabled=false
assert_lacks "credentials listed but enabled=false renders no block" cred-off 'credentials:'

cred_cm cred-env -f "$CRED_VALUES"
# toYaml single-quotes the value and sorts keys; both are plain YAML the collector reads the same way.
assert_has "credentials render as declared: the license entry" cred-env "token: '{{env.COLLECTOR_LICENSE_TOKEN}}'"

assert_has "credentials render as declared: the cloud entry" cred-env 'mode: auto'
cred_dep cred-env-dep -f "$CRED_VALUES" --set 'collector.extraEnv[0].name=COLLECTOR_LICENSE_TOKEN' --set 'collector.extraEnv[0].value=x'
assert_has "the token env var is supplied through extraEnv" cred-env-dep 'name: COLLECTOR_LICENSE_TOKEN'

cred_cm cred-file -f "$FILE_VALUES"
assert_has "a tokenFile credential renders as declared" cred-file 'tokenFile: /var/run/secrets/duplo/license/token'
assert_lacks "a file-only list renders no cloud entry" cred-file 'type: cloud'
cred_dep cred-file-dep -f "$FILE_VALUES"
assert_has "extraVolumes reaches the collector pod" cred-file-dep 'secretName: my-license'
assert_has "extraVolumeMounts reaches the collector container" cred-file-dep 'mountPath: /var/run/secrets/duplo/license'

assert_render_fails "auth enabled with no credentials is refused" \
  'needs collector.auth.credentials' \
  --set collector.auth.enabled=true

assert_render_fails "a literal collector token is refused" \
  'collector.auth.credentials[0].token is a literal value' \
  --set collector.auth.enabled=true \
  --set 'collector.auth.credentials[0].type=license' \
  --set 'collector.auth.credentials[0].token=abc123'
assert_render_fails "the literal token check names the offending entry index" \
  'collector.auth.credentials[1].token' \
  --set collector.auth.enabled=true \
  --set 'collector.auth.credentials[0].type=cloud' \
  --set 'collector.auth.credentials[1].type=license' \
  --set 'collector.auth.credentials[1].token=abc123'
# An env placeholder, a tokenFile and a cloud entry already render in the cases above; this
# pins the guard itself against refusing them.
cred_cm cred-env-guard -f "$CRED_VALUES"
assert_has "the literal token check lets an env placeholder and a cloud entry through" cred-env-guard 'type: cloud'
cred_cm cred-file-guard -f "$FILE_VALUES"
assert_has "the literal token check lets a tokenFile through" cred-file-guard 'tokenFile:'

echo "deny list and authority"

render cfg-default templates/configmap.yaml
for i_col in "0:Payload" "1:AdditionalHeaders" "2:QueryString"; do
  if grep -Fq "Analytics__Streams__audit-api-usage__DeniedColumns__${i_col%%:*}: \"${i_col#*:}\"" "$RENDER_DIR/cfg-default.yaml"; then
    pass "default deny list renders index ${i_col%%:*} (${i_col#*:})"
  else
    fail "default deny list renders index ${i_col%%:*} (${i_col#*:})"
  fi
done
if grep -Fq 'DeniedColumns__3' "$RENDER_DIR/cfg-default.yaml"; then
  fail "default deny list has exactly three entries"
else
  pass "default deny list has exactly three entries"
fi
if grep -Fq 'DuploCloud__Authority: "https://controlplane.prod-apps.duplocloud.net"' "$RENDER_DIR/cfg-default.yaml"; then
  pass "authority is the control plane URL without the trailing slash"
else
  fail "authority is the control plane URL without the trailing slash"
fi

render cfg-override templates/configmap.yaml \
  --set 'analytics.deniedColumns={Payload,Foo}' --set collector.controlPlaneUrl=https://cp.example.test//
if grep -Fq '__DeniedColumns__1: "Foo"' "$RENDER_DIR/cfg-override.yaml" \
  && ! grep -Fq 'DeniedColumns__2' "$RENDER_DIR/cfg-override.yaml" \
  && ! grep -Fq 'AdditionalHeaders' "$RENDER_DIR/cfg-override.yaml"; then
  pass "analytics.deniedColumns override replaces the whole list"
else
  fail "analytics.deniedColumns override replaces the whole list"
fi
if grep -Fq 'DuploCloud__Authority: "https://cp.example.test"' "$RENDER_DIR/cfg-override.yaml"; then
  pass "authority trims every trailing slash"
else
  fail "authority trims every trailing slash"
fi

# A blank list item is a YAML null; `quote` skips nil, which would render a key with no value and
# make the API server reject the ConfigMap (data values must be strings).
render cfg-blank-denied templates/configmap.yaml \
  --set 'analytics.deniedColumns[0]=Payload' --set 'analytics.deniedColumns[1]=null' --set 'analytics.deniedColumns[2]=QueryString'
if grep -Fq '__DeniedColumns__1: ""' "$RENDER_DIR/cfg-blank-denied.yaml" \
  && ! grep -Eq '__DeniedColumns__[0-9]+:[[:space:]]*$' "$RENDER_DIR/cfg-blank-denied.yaml"; then
  pass "a blank analytics.deniedColumns entry renders an empty string, not a null"
else
  fail "a blank analytics.deniedColumns entry renders an empty string, not a null"
fi

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
