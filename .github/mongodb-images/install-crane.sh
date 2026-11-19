#!/usr/bin/env bash
# Installs crane into /usr/local/bin, pinned by version and per-arch release checksum.
set -euo pipefail
VERSION=v0.22.1
case "$(uname -m)" in
  x86_64) asset=x86_64 sum=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0 ;;
  aarch64) asset=arm64 sum=898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110 ;;
  *) echo "no crane build for $(uname -m)" >&2; exit 1 ;;
esac
url=https://github.com/google/go-containerregistry/releases/download/$VERSION/go-containerregistry_Linux_$asset.tar.gz
curl -fsSLo /tmp/crane.tgz "$url"
echo "$sum  /tmp/crane.tgz" | sha256sum -c -
sudo tar -xzf /tmp/crane.tgz -C /usr/local/bin crane
crane version
