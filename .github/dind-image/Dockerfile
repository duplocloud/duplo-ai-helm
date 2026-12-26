# Duplo agent's Docker-in-Docker sidecar: docker 29.10.2-dind, which already carries Go 1.27.5 on
# dockerd, the CLI, and docker-proxy (CVE-2026-97044, CVE-2026-97048, CVE-2026-97049, CVE-2026-97050,
# CVE-2026-97053). Alpine's busybox is still 1.38.0-r9 (CVE-2026-124747) and shadow-libs is still
# 4.20.4-r1 (CVE-2026-150246), so those packages are upgraded here. ctr, the containerd CLI, still
# carries golang.org/x/net 0.60.0 and goes, since dockerd is the only client of this container's
# containerd. buildx 0.39.1 and compose 5.8.1 in 29.10.2 are still Go 1.27.4 binaries, and both
# still carry patchable module Highs, so this stage rebuilds them on the current golang 1.27 image
# with golang.org/x/net 0.64.0 and, for buildx, github.com/moby/go-archive 0.3.0.
# Published tag: 29.10.2-dind-p1.
FROM golang:1.27-bookworm@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e AS plugins
ARG TARGETARCH
RUN git clone --depth 1 --branch v0.39.1 https://github.com/docker/buildx.git /src/buildx \
  && cd /src/buildx \
  && go get github.com/moby/go-archive@v0.3.0 golang.org/x/net@v0.64.0 \
  && CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -mod=mod -trimpath \
       -ldflags "-w -X github.com/docker/buildx/version.Version=v0.39.1" \
       -o /go/bin/buildx ./cmd/buildx \
  && git clone --depth 1 --branch v5.8.1 https://github.com/docker/compose.git /src/compose \
  && cd /src/compose \
  && go get golang.org/x/net@v0.64.0 \
  && CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH go build -mod=mod -trimpath \
       -ldflags "-w -X github.com/docker/compose/v5/internal.Version=v5.8.1" \
       -o /go/bin/docker-compose ./cmd

FROM docker.io/library/docker:29.10.2-dind@sha256:2e5afaf0dca61bfd7da2939d4d446772b9fdcd2f9da0d18a4613d4a454dfb30c
COPY --from=plugins /go/bin/buildx /usr/local/libexec/docker/cli-plugins/docker-buildx
COPY --from=plugins /go/bin/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
RUN apk add --no-cache --upgrade busybox busybox-binsh ssl_client shadow-libs shadow-subids \
  && rm /usr/local/bin/ctr
