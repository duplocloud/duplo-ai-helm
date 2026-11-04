# Official mongo 7.0.14 (Ubuntu 22.04) with libbrotli1 patched for CVE-2026-111497.
# The base runs as root (USER unset) and its entrypoint drops to the mongodb user, so no USER line.
FROM quay.io/duplocloud/mongodb:7.0.14@sha256:0032d2ca20db5fa34926f196c8a43b74e34ed239a7f2453ff1505b6f12ba8ea6
RUN apt-get update -qq && apt-get install -y --only-upgrade libbrotli1 && rm -rf /var/lib/apt/lists/* /var/cache/apt/*
