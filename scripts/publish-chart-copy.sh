#!/usr/bin/env bash
# Copies a pushed chart to its duplo-ai path. The chart keeps the name helpdesk, so helm push lands it at the old path.
set -euo pipefail

version=${1:?usage: publish-chart-copy.sh <version>}
src=quay.io/duplocloud/helpdesk:$version
dst=quay.io/duplocloud/duplo-ai:$version
oci=oci://quay.io/duplocloud/duplo-ai

fail() { echo "chart copy to $oci failed: $*" >&2; exit 1; }

crane copy "$src" "$dst" || fail "crane copy $src $dst"

src_digest=$(crane digest "$src") || fail "no digest for $src"
dst_digest=$(crane digest "$dst") || fail "no digest for $dst"
[ "$src_digest" = "$dst_digest" ] || fail "digest mismatch ($src_digest vs $dst_digest)"

pull_dir=$(mktemp -d)
trap 'rm -rf "$pull_dir"' EXIT
helm pull "$oci" --version "$version" --destination "$pull_dir" || fail "helm pull $oci --version $version"
echo "Chart copied and pulled back from $oci:$version"
