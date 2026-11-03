#!/usr/bin/env bash
# Pushes the OCI layouts in LAYOUT_DIR to $REPO and tags each image's index, refusing a tag that already exists.
# Usage: publish.sh LAYOUT_DIR, with REPO, BITNAMI_TAG and OFFICIAL_TAG set and crane logged in to the registry.
set -euo pipefail
shopt -s inherit_errexit
cd "$1"

tags=$(crane ls "$REPO")
for t in "$BITNAMI_TAG" "$OFFICIAL_TAG"; do
  if grep -qxF "$t" <<<"$tags"; then
    echo "::error::$REPO:$t already exists. Rollback is the previous tag, so nothing was pushed."
    exit 1
  fi
done

push() { # layout
  local digest
  [ "$(jq '.manifests | length' "$1/index.json")" = 1 ] || { echo "::error::$1 holds more than one manifest" >&2; exit 1; }
  digest=$(jq -r '.manifests[0].digest' "$1/index.json")
  crane push "$1" "$REPO@$digest" >/dev/null
  echo "$REPO@$digest"
}

# Per-arch manifests go up by digest, untagged, and the tagged index is what keeps them in the registry.
bitnami=$(push bitnami-amd64)
official_amd64=$(push official-amd64)
official_arm64=$(push official-arm64)
crane index append -m "$bitnami" -t "$REPO:$BITNAMI_TAG"
crane index append -m "$official_amd64" -m "$official_arm64" -t "$REPO:$OFFICIAL_TAG"

{
  echo "| Tag | Index digest | Platform | Manifest digest |"
  echo "| --- | --- | --- | --- |"
  for t in "$BITNAMI_TAG" "$OFFICIAL_TAG"; do
    index=$(crane digest "$REPO:$t")
    crane manifest "$REPO:$t" | jq -r --arg t "$t" --arg i "$index" \
      '.manifests[] | "| `\($t)` | `\($i)` | \(.platform.os)/\(.platform.architecture) | `\(.digest)` |"'
  done
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
