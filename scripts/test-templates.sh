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

failures=0

# images_in <template-path> [extra helm --set args...] — unique `image:` values in one template
images_in() {
  local template="$1"
  shift
  helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$template" "$@" \
    | sed -n 's/^[[:space:]]*image:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    | sort -u \
    | paste -sd, -
}

# expect <label> <expected> <actual>
expect() {
  local label="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    printf '  ok    %s\n' "$label"
  else
    printf '  FAIL  %s\n        expected: %s\n        actual:   %s\n' "$label" "$expected" "$actual"
    failures=$((failures + 1))
  fi
}

echo "mongodump backup image"

expect "defaults to the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" \
  "$(images_in templates/mongodb-backup/cronjob.yaml)"

expect "honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" \
  "$(images_in templates/mongodb-backup/cronjob.yaml --set mongodbBackup.image.tag=7.0.20)"

expect "falls back to mongodb.image when mongodbBackup.image is unset" \
  "example.test/custom/mongodb:1.2.3" \
  "$(images_in templates/mongodb-backup/cronjob.yaml \
      --set mongodbBackup.image=null \
      --set mongodb.image.registry=example.test \
      --set mongodb.image.repository=custom/mongodb \
      --set mongodb.image.tag=1.2.3)"

expect "leaves the mongodb sub-chart image alone" \
  "$MONGODB_IMAGE_PINNED" \
  "$(images_in charts/mongodb/templates/standalone/dep-sts.yaml)"

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
