#!/usr/bin/env bash
# Pushes the per-arch OCI layouts in LAYOUT_DIR to $REPO and tags their index $TAG, never moving a tag that already
# exists. Usage: publish.sh LAYOUT_DIR, with REPO and TAG set and crane logged in to the registry.
set -euo pipefail
shopt -s inherit_errexit
cd "$1"

digest() { # layout
  [ "$(jq '.manifests | length' "$1/index.json")" = 1 ] || { echo "::error::$1 holds more than one manifest" >&2; exit 1; }
  jq -r '.manifests[0].digest' "$1/index.json"
}
amd64=$(digest dind-amd64)
arm64=$(digest dind-arm64)

# Asks for the tag itself, since the tag list lags a push by up to a minute. Only MANIFEST_UNKNOWN means absent.
exists() {
  local out
  out=$(crane digest "$REPO:$TAG" 2>&1) && return
  grep -q MANIFEST_UNKNOWN <<<"$out" && return 1
  echo "::error::Could not read $REPO:$TAG. $out" >&2
  exit 1
}

# An existing tag passes only when its index lists exactly these manifests, so a rerun of the job finishes a partial
# publish. Anything else is refused before the first push, since rollback is the previous tag.
if exists; then
  have=$(crane manifest "$REPO:$TAG" | jq -r '.manifests[]?.digest' | sort)
  [ "$have" = "$(printf '%s\n' "$amd64" "$arm64" | sort)" ] || {
    echo "::error::$REPO:$TAG already exists with other manifests. Rollback is the previous tag, so nothing was pushed." \
      "To finish a partial publish, re-run the failed publish job of the run that tagged $TAG. A fresh dispatch rebuilds with new digests."
    exit 1
  }
else
  # Per-arch manifests go up by digest, untagged, and the tagged index is what keeps them in the registry.
  crane push dind-amd64 "$REPO@$amd64" >/dev/null
  crane push dind-arm64 "$REPO@$arm64" >/dev/null
  crane index append -m "$REPO@$amd64" -m "$REPO@$arm64" -t "$REPO:$TAG"
fi

{
  echo "| Tag | Index digest | Platform | Manifest digest |"
  echo "| --- | --- | --- | --- |"
  index=$(crane digest "$REPO:$TAG")
  crane manifest "$REPO:$TAG" | jq -r --arg t "$TAG" --arg i "$index" \
    '.manifests[] | "| `\($t)` | `\($i)` | \(.platform.os)/\(.platform.architecture) | `\(.digest)` |"'
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
