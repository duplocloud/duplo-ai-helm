#!/usr/bin/env bash
# Secret scan the dev publisher runs before it packages a chart.
set -euo pipefail

# [[allowlists]] is ignored with no error on gitleaks older than 8.25.0.
gitleaks_version=8.30.1
gitleaks_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gitleaks_config="$gitleaks_root/.github/gitleaks.toml"

gitleaks_platform() {
  case "$(uname -s) $(uname -m)" in
    "Darwin arm64") printf '%s\n' darwin_arm64 ;;
    "Darwin x86_64") printf '%s\n' darwin_x64 ;;
    "Linux aarch64") printf '%s\n' linux_arm64 ;;
    "Linux x86_64") printf '%s\n' linux_x64 ;;
    *)
      echo "gitleaks: no pinned binary for $(uname -s) $(uname -m)" >&2
      return 1
      ;;
  esac
}

gitleaks_checksum() {
  case "$1" in
    darwin_arm64) printf '%s\n' 'b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5' ;;
    darwin_x64) printf '%s\n' 'dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709' ;;
    linux_arm64) printf '%s\n' 'e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080' ;;
    linux_x64) printf '%s\n' '551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb' ;;
    *)
      echo "gitleaks: no checksum for $1" >&2
      return 1
      ;;
  esac
}

gitleaks_install() {
  local platform bin sum tarball dir
  platform="$(gitleaks_platform)"
  dir="${TMPDIR:-/tmp}/gitleaks-${gitleaks_version}-${platform}"
  bin="$dir/gitleaks"
  if [ -x "$bin" ] && [ "$("$bin" version 2>/dev/null | tr -d '[:space:]')" = "$gitleaks_version" ]; then
    printf '%s\n' "$bin"
    return
  fi
  sum="$(gitleaks_checksum "$platform")"
  mkdir -p "$dir"
  tarball="$dir/gitleaks.tar.gz"
  curl -fsSL -o "$tarball" \
    "https://github.com/gitleaks/gitleaks/releases/download/v${gitleaks_version}/gitleaks_${gitleaks_version}_${platform}.tar.gz"
  # set -e is ignored inside $(gitleaks_install).
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s  %s\n' "$sum" "$tarball" | sha256sum -c - >/dev/null || return 1
  else
    printf '%s  %s\n' "$sum" "$tarball" | shasum -a 256 -c - >/dev/null || return 1
  fi
  tar -xzf "$tarball" -C "$dir" gitleaks
  chmod +x "$bin"
  rm -f "$tarball"
  printf '%s\n' "$bin"
}

gitleaks_scan() {
  local source="${1:-$gitleaks_root}"
  local bin
  bin="$(gitleaks_install)"
  local report=()
  if [ -n "${GITLEAKS_REPORT:-}" ]; then
    report=(--report-format json --report-path "$GITLEAKS_REPORT")
  fi
  # bash 3.2 set -u treats an empty "${report[@]}" as unbound.
  "$bin" detect --config "$gitleaks_config" --source "$source" --redact --no-banner ${report[@]+"${report[@]}"}
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  gitleaks_scan "${1:-}"
fi
