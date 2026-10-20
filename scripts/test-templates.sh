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
BACKUP_IMAGE_DEFAULT="quay.io/duplocloud/mongodb:7.0.14"
# The image the mongodb sub-chart itself is pinned to. The backup fix must not move this.
MONGODB_IMAGE_PINNED="quay.io/duplocloud/mongodb:7.0.14-debian-12-r3"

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
  helm template test "$CHART_DIR" --set backend.persistence.storageClass=standard \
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
