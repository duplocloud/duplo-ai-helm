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

echo
echo "hardened helper images"

BUSYBOX_IMAGE_DEFAULT="quay.io/duplocloud/dhi-busybox:1-debian13"
AWSCLI_IMAGE_DEFAULT="quay.io/duplocloud/dhi-awscli:2-debian13"
BACKEND_DEPLOYMENT=templates/backend/deployment.yaml
COLLECTOR_DEPLOYMENT=templates/collector/deployment.yaml
BEDROCK_JOB=templates/bedrock-subscription/job.yaml
COLLECTOR=(
  --set collector.enabled=true
  --set collector.product.instance=test
  --set collector.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/test
)

# assert_contains <label> <needle> <name> — a literal line fragment appears in the render
assert_contains() {
  if grep -qF -- "$2" "$RENDER_DIR/$3.yaml"; then pass "$1"; else fail "$1" "missing: $2"; fi
}
# assert_count <label> <needle> <expected> <name> — how many render lines contain the fragment
assert_count() {
  local n; n=$(grep -cF -- "$2" "$RENDER_DIR/$4.yaml" || true)
  if [ "$n" = "$3" ]; then pass "$1"; else fail "$1" "expected $3 lines with: $2" "found:    $n"; fi
}

render backend-default "$BACKEND_DEPLOYMENT"
assert_uses "backend wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" backend-default
assert_not_uses "backend wait no longer pulls busybox:1.36" "busybox:1.36" backend-default
assert_contains "backend wait connects with nc -e (busybox nc has no -z)" "until nc -w 5 test-mongodb 27017 -e true; do" backend-default
assert_contains "backend wait runs as the hardened image's nonroot uid" "runAsUser: 65532" backend-default

render backend-digest "$BACKEND_DEPLOYMENT" --set busyboxImage.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000
assert_uses "busyboxImage.digest replaces the tag" \
  "quay.io/duplocloud/dhi-busybox@sha256:0000000000000000000000000000000000000000000000000000000000000000" backend-digest

render collector-incluster "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}"
assert_uses "collector wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" collector-incluster
assert_not_uses "collector wait no longer pulls mongo:8.3.4" "mongo:8.3.4" collector-incluster
assert_contains "collector wait targets the in-cluster Service" "if nc -w 5 test-mongodb 27017 -e true; then" collector-incluster

render collector-selfhosted "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" "${SELF_HOSTED[@]}"
assert_contains "collector wait follows the self-hosted Service" "if nc -w 5 test-mongodb-selfhosted 27017 -e true; then" collector-selfhosted

render collector-external "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" --set mongodb.enabled=false
assert_not_uses "no collector wait for an external MongoDB" "$BUSYBOX_IMAGE_DEFAULT" collector-external

render bedrock-default "$BEDROCK_JOB"
assert_images "Bedrock job runs on the hardened AWS CLI and busybox" \
  "$AWSCLI_IMAGE_DEFAULT,$BUSYBOX_IMAGE_DEFAULT" bedrock-default
assert_contains "Bedrock script runs on the copied busybox shell" "- /shell/busybox" bedrock-default
assert_count "Bedrock containers are nonroot with nothing to escalate" "allowPrivilegeEscalation: false" 2 bedrock-default
assert_contains "Bedrock job keeps the completion message" 'echo "Bedrock subscription setup complete."' bedrock-default

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
