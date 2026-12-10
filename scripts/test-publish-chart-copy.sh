#!/usr/bin/env bash
# The chart copy to duplo-ai must be digest-verified and pulled back from the new path, and any failure must stop the publish.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin"

# crane digest answers from STUB_DST_DIGEST for the new path so a case can force a mismatch.
cat > "$W/bin/crane" <<'STUB'
#!/bin/sh
echo "crane $*" >> "$STUB_CALLS"
if [ "$1" = digest ]; then
  case "$2" in
    *duplo-ai*) echo "${STUB_DST_DIGEST:-sha256:aaa}" ;;
    *) echo sha256:aaa ;;
  esac
fi
STUB
cat > "$W/bin/helm" <<'STUB'
#!/bin/sh
echo "helm $*" >> "$STUB_CALLS"
[ "${STUB_HELM_FAIL:-0}" = 1 ] && exit 1
exit 0
STUB
chmod +x "$W/bin/crane" "$W/bin/helm"

failed=0
check() {
  if [ "$2" = "$3" ]; then
    echo "PASS: $1"
  else
    echo "FAIL: $1 (got '$2', want '$3')" >&2
    failed=1
  fi
}

env_run() {
  local err=$1
  shift
  : > "$W/calls"
  set +e
  env PATH="$W/bin:$PATH" STUB_CALLS="$W/calls" "$@" "$root/scripts/publish-chart-copy.sh" 1.1.0 >/dev/null 2>"$err"
  rc=$?
  set -e
}

env_run "$W/err_ok"
check "copies helpdesk:<v> to duplo-ai:<v>" "$(grep -c '^crane copy quay.io/duplocloud/helpdesk:1.1.0 quay.io/duplocloud/duplo-ai:1.1.0$' "$W/calls")" "1"
check "pulls from the new path" "$(grep -c '^helm pull oci://quay.io/duplocloud/duplo-ai --version 1.1.0' "$W/calls")" "1"

env_run "$W/err_mismatch" STUB_DST_DIGEST=sha256:bbb
rc_mismatch=$rc
check "digest mismatch fails" "$rc_mismatch" "1"

env_run "$W/err_pull" STUB_HELM_FAIL=1
rc_pull=$rc
check "helm pull failure fails the script" "$rc_pull" "1"
check "failure message names the new path" "$(grep -c 'oci://quay.io/duplocloud/duplo-ai' "$W/err_pull")" "1"

exit "$failed"
