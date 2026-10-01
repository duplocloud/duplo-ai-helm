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

# hardened=false: image.* is the fallback provider image, so an inherited backup follows it there.
render selfhosted-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=false \
  --set mongodbBackup.image=null \
  --set mongodb.selfHosted.image.repository=example.test/selfhosted-mongo \
  --set mongodb.selfHosted.image.tag=9.9.9
assert_images "selfHosted: image=null inherits the selfHosted provider image" \
  "example.test/selfhosted-mongo:9.9.9" selfhosted-inherit

# mongodb.selfHosted.hardened is on by default and swaps in the Docker Hardened Images tags, which
# exist for linux/amd64 only. A backup on their tools image must carry the amd64 node requirement;
# the default backup image is multi-arch and must not. Both cases set the flag explicitly so they
# still say what they test if the default moves again.
render selfhosted-hardened-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=true \
  --set mongodbBackup.image=null
assert_images "selfHosted hardened: image=null runs on the hardened tools image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:70ec8495bc60dc1cced1e769cc59aea4e2d02661ccb144b60152461fc66ece41" selfhosted-hardened-inherit
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-inherit.yaml"; then
  pass "selfHosted hardened: the tools-image backup requires amd64 nodes"
else
  fail "selfHosted hardened: the tools-image backup requires amd64 nodes" "no kubernetes.io/arch requirement in the render"
fi

render selfhosted-hardened-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" --set mongodb.selfHosted.hardened=true
assert_images "selfHosted hardened: the backup still defaults to the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" selfhosted-hardened-default
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-default.yaml"; then
  fail "selfHosted hardened: the multi-arch backup is not pinned to amd64" "found a kubernetes.io/arch requirement"
else
  pass "selfHosted hardened: the multi-arch backup is not pinned to amd64"
fi

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
