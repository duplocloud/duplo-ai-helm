#!/usr/bin/env bash
# Pushes the OCI layouts in LAYOUT_DIR to $REPO and tags each image's index, never moving a tag that already exists.
# Usage: publish.sh LAYOUT_DIR, with REPO, BITNAMI_TAG and OFFICIAL_TAG set and crane logged in to the registry.
set -euo pipefail
shopt -s inherit_errexit
cd "$1"

digest() { # layout
  [ "$(jq '.manifests | length' "$1/index.json")" = 1 ] || { echo "::error::$1 holds more than one manifest" >&2; exit 1; }
  jq -r '.manifests[0].digest' "$1/index.json"
}
bitnami=$(digest bitnami-amd64)
official_amd64=$(digest official-amd64)
official_arm64=$(digest official-arm64)

# Asks for the tag itself, since the tag list lags a push by up to a minute. Only MANIFEST_UNKNOWN means absent.
exists() { # tag
  local out
  out=$(crane digest "$REPO:$1" 2>&1) && return
  grep -q MANIFEST_UNKNOWN <<<"$out" && return 1
  echo "::error::Could not read $REPO:$1, so nothing was pushed. $out" >&2
  exit 1
}

# An existing tag passes only when its index lists exactly these manifests, so a rerun of the job finishes a partial
# publish. Anything else is refused before the first push, since rollback is the previous tag.
check() { # tag, digest...
  local t=$1 have
  shift
  exists "$t" || return 0
  have=$(crane manifest "$REPO:$t" | jq -r '.manifests[]?.digest' | sort)
  [ "$have" = "$(printf '%s\n' "$@" | sort)" ] && return
  echo "::error::$REPO:$t already exists with other manifests. Rollback is the previous tag, so nothing was pushed." \
    "To finish a partial publish, re-run the failed publish job of the run that tagged $t. A fresh dispatch rebuilds with new digests."
  exit 1
}
check "$BITNAMI_TAG" "$bitnami"
check "$OFFICIAL_TAG" "$official_amd64" "$official_arm64"

# Per-arch manifests go up by digest, untagged, and the tagged index is what keeps them in the registry.
crane push bitnami-amd64 "$REPO@$bitnami" >/dev/null
crane push official-amd64 "$REPO@$official_amd64" >/dev/null
crane push official-arm64 "$REPO@$official_arm64" >/dev/null
exists "$BITNAMI_TAG" || crane index append -m "$REPO@$bitnami" -t "$REPO:$BITNAMI_TAG"
exists "$OFFICIAL_TAG" || crane index append -m "$REPO@$official_amd64" -m "$REPO@$official_arm64" -t "$REPO:$OFFICIAL_TAG"

{
  echo "| Tag | Index digest | Platform | Manifest digest |"
  echo "| --- | --- | --- | --- |"
  for t in "$BITNAMI_TAG" "$OFFICIAL_TAG"; do
    index=$(crane digest "$REPO:$t")
    crane manifest "$REPO:$t" | jq -r --arg t "$t" --arg i "$index" \
      '.manifests[] | "| `\($t)` | `\($i)` | \(.platform.os)/\(.platform.architecture) | `\(.digest)` |"'
  done
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
