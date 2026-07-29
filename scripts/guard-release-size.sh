#!/usr/bin/env bash
#
# Fails when the packaged chart would push a helm release Secret past the Kubernetes size cap.
#
# helm stores each release as base64(gzip(json(release))) in Secret.data.release, and every packaged
# file is embedded in that payload. Packed bytes recompress to roughly the tgz size, so the stored
# value lands near tgz * 4/3.
#
# Usage: scripts/guard-release-size.sh <packaged-chart.tgz>
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "usage: scripts/guard-release-size.sh <packaged-chart.tgz>" >&2
  exit 2
fi

CHART_TGZ="$1"

SECRET_CAP=1048576  # Kubernetes rejects Secret data over 1 MiB
BUDGET=838860       # 80% of the cap, leaving room for rendered manifests and user values

if [ ! -f "$CHART_TGZ" ]; then
  echo "Error: packaged chart not found: ${CHART_TGZ}" >&2
  exit 1
fi

# wc pads its output on BSD but not GNU; strip whitespace so the arithmetic and the log agree.
PACKED=$(wc -c < "$CHART_TGZ" | tr -d '[:space:]')
ESTIMATE=$((PACKED * 4 / 3))

echo "packaged chart: ${PACKED} bytes; estimated release Secret: ${ESTIMATE} bytes; budget: ${BUDGET} bytes (cap ${SECRET_CAP})"

if [ "$ESTIMATE" -le "$BUDGET" ]; then
  echo "✓ release Secret size within budget"
  exit 0
fi

echo "Error: chart is too large - helm upgrades will fail with 'Secret ... is invalid: data: Too long'" >&2
echo "Largest packaged entries (KiB):"

# Sizes come from du over an extracted copy rather than from `tar tzvf`, whose size column sits in a
# different field on GNU tar than on bsdtar. `du -k` pins the block size to 1 KiB on both.
# awk, not `head`, does the truncating: head closes the pipe early, which trips pipefail and would
# mask the exit 1 below with SIGPIPE (141).
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
tar xzf "$CHART_TGZ" -C "$workdir"
( cd "$workdir" && du -ak . | sort -rn | awk 'NR<=20' )

exit 1
