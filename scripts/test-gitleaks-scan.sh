#!/usr/bin/env bash
# The dev publisher must refuse a checkout whose history contains a secret, and build must wait on that scan.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/gitleaks-scan.sh
source "$root/scripts/gitleaks-scan.sh"

# Ignore the caller's git config so a fixture commit does not try to sign.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }

python3 - "$root/.github/workflows/dev-publish.yml" <<'PY'
import sys
from pathlib import Path

lines = Path(sys.argv[1]).read_text().splitlines()
try:
    start = lines.index("jobs:")
except ValueError:
    sys.exit("dev-publish.yml has no jobs key")
jobs = {}
name = None
buf = []
for line in lines[start + 1:]:
    if line.startswith("  ") and not line.startswith("   ") and line.endswith(":") and not line.lstrip().startswith("#"):
        if name is not None:
            jobs[name] = buf
        name = line.strip()[:-1]
        buf = []
    elif name is not None:
        buf.append(line)
if name is not None:
    jobs[name] = buf

def job_has(job, text):
    return any(line.strip() == text for line in jobs.get(job, []))

if "gitleaks" not in jobs:
    sys.exit("dev-publish.yml has no gitleaks job")
body = "\n".join(jobs["gitleaks"])
if "scripts/gitleaks-scan.sh" not in body:
    sys.exit("gitleaks job does not run scripts/gitleaks-scan.sh")
if "scripts/test-gitleaks-scan.sh" not in body:
    sys.exit("gitleaks job does not run the scan test")
if not job_has("gitleaks", "fetch-depth: 0"):
    sys.exit("gitleaks job does not fetch full history")
if not job_has("build", "needs: gitleaks"):
    sys.exit("build does not wait on gitleaks")
PY

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git_commit() {
  git -C "$1" -c user.email=fixture@local -c user.name=fixture commit -q -m "$2"
}

new_repo() {
  local dir="$work/$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  printf '%s\n' "$dir"
}

bearer() {
  printf 'curl -H "Authorization: Bearer %s" https://api.example.com\n' "$1"
}

assert_clean() {
  local out
  if ! out="$(gitleaks_scan "$1" 2>&1)"; then
    printf '%s\n' "$out" >&2
    fail "$2"
  fi
}

assert_leak() {
  local out
  if out="$(gitleaks_scan "$1" 2>&1)"; then
    printf '%s\n' "$out" >&2
    fail "$2"
  fi
}

dir="$(new_repo clean)"
printf 'no secrets here\n' > "$dir/README.md"
git -C "$dir" add README.md
git_commit "$dir" "clean"
assert_clean "$dir" "a checkout with no secret must pass"

dir="$(new_repo placeholder)"
bearer 'YOUR_TOKEN' > "$dir/example.sh"
git -C "$dir" add example.sh
git_commit "$dir" "placeholder"
assert_clean "$dir" "YOUR_TOKEN must pass"

dir="$(new_repo token)"
bearer "$(openssl rand -hex 20)" > "$dir/example.sh"
git -C "$dir" add example.sh
git_commit "$dir" "token"
assert_leak "$dir" "a generated bearer token must fail the scan"

prefix="$(sed -n 's/^keywords = \["\(.*\)"\]/\1/p' "$gitleaks_config")"
[ -n "$prefix" ] || fail "could not read the duplocloud-api-key keyword"
dir="$(new_repo duplo)"
bearer "${prefix}$(openssl rand -hex 12)" > "$dir/example.sh"
git -C "$dir" add example.sh
git_commit "$dir" "duplo key"
GITLEAKS_REPORT="$work/duplo.json" assert_leak "$dir" "a generated DuploCloud API key must fail the scan"
python3 - "$work/duplo.json" <<'PY'
import json
import sys
ids = {item.get("RuleID") for item in json.load(open(sys.argv[1]))}
if "duplocloud-api-key" not in ids:
    sys.exit("duplocloud-api-key did not fire")
PY

dir="$(new_repo history)"
bearer "$(openssl rand -hex 20)" > "$dir/example.sh"
git -C "$dir" add example.sh
git_commit "$dir" "add secret"
printf 'removed\n' > "$dir/example.sh"
git -C "$dir" add example.sh
git_commit "$dir" "remove secret"
assert_leak "$dir" "a secret that only an earlier commit holds must fail the scan"

echo "ok  gitleaks scan"
