# Duplo agent's Docker-in-Docker sidecar: docker 29.10.2-dind with Alpine's busybox (CVE-2026-124747) and shadow
# (CVE-2026-150246) security updates. ctr, the containerd CLI, goes because dockerd is the only client of this
# container's containerd. Every Docker binary stays as Docker released it. Rebuilding buildx or compose to raise a Go
# module would ship a binary that no longer matches Docker's signature on it.
FROM docker.io/library/docker:29.10.2-dind@sha256:2e5afaf0dca61bfd7da2939d4d446772b9fdcd2f9da0d18a4613d4a454dfb30c
RUN apk add --no-cache --upgrade busybox busybox-binsh ssl_client shadow-libs shadow-subids \
  && rm /usr/local/bin/ctr
