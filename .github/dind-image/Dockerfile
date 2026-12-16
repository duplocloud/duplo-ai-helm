# Duplo agent's Docker-in-Docker sidecar: docker 29.9.3-dind with Alpine's zlib (CVE-2026-4738), git
# (CVE-2026-105437, CVE-2026-111760, CVE-2026-114466), openssl (CVE-2026-107494, CVE-2026-124709), and
# busybox (CVE-2026-140044) security updates, and a buildx built on golang.org/x/net 0.62.0
# (CVE-2026-78663). ctr, the containerd CLI, carries the same x/net flaw and goes, since dockerd is the
# only client of this container's containerd. busybox is upgraded without an exact revision because
# Alpine 3.24 currently publishes different revisions per arch (r34 on x86_64, r32 on aarch64).
FROM docker.io/library/docker:29.9.3-dind@sha256:08a98015fce594af7c382883bea080ea206de74402a95da9dc52b6428c8cd121
COPY --from=docker.io/docker/buildx-bin:0.39.0@sha256:aa2eb88bded47a9ea6f6eb88eb2db525ac55c3fa10b7e0d683035d5e4acc2050 \
  /buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
RUN apk add --no-cache --upgrade busybox busybox-binsh ssl_client \
  && apk add --no-cache zlib=1.4-r0 git=2.54.1-r0 openssl=3.5.10-r0 libssl3=3.5.10-r0 libcrypto3=3.5.10-r0 \
  && rm /usr/local/bin/ctr
