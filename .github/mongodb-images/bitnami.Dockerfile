# Bitnami-layout MongoDB 8.0 server: the frozen bitnamilegacy 8.0.13 filesystem (uid 1001, /bitnami/mongodb, entrypoint
# and initdb handling) with current 8.0.x mongod/mongos, database tools and mongosh, the Debian security updates, and
# Bitnami's Go helpers rebuilt on a current toolchain. amd64 only, since MongoDB publishes no debian12 aarch64 server.
FROM docker.io/library/golang:1.27.3-bookworm@sha256:dc0963f32053e4bc451d24d87e3892d42d01021b61f093e98eb95c0352bb84b0 AS helpers
ENV CGO_ENABLED=0 GOFLAGS=-trimpath
RUN go install github.com/bitnami/wait-for-port@v1.0.11 \
 && go install github.com/bitnami/render-template@v1.0.10 \
 && go install github.com/mikefarah/yq/v4@v4.54.2

FROM docker.io/bitnamilegacy/mongodb:8.0.13@sha256:2579e968033ec9f97035e91a215a4fb3943eb706eb3871b3d0d1d072e2f45605
USER root
ARG MONGOD=8.0.34
ARG TOOLS=100.20.1
ARG MONGOSH=2.14.1
ARG DL=https://fastdl.mongodb.org
# The SPDX files describe the binaries replaced here, and scanners would report their stale versions.
RUN apt-get update -qq && apt-get upgrade -y -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates \
 && mkdir /tmp/server /tmp/tools /tmp/mongosh \
 && curl -fsSL "$DL/linux/mongodb-linux-x86_64-debian12-$MONGOD.tgz" | tar xz -C /tmp/server --strip-components=1 \
 && curl -fsSL "$DL/tools/db/mongodb-database-tools-debian12-x86_64-$TOOLS.tgz" | tar xz -C /tmp/tools --strip-components=1 \
 && curl -fsSL "https://downloads.mongodb.com/compass/mongosh-$MONGOSH-linux-x64.tgz" | tar xz -C /tmp/mongosh --strip-components=1 \
 && install -m 0755 /tmp/server/bin/mongod /tmp/server/bin/mongos /tmp/tools/bin/* /tmp/mongosh/bin/mongosh /opt/bitnami/mongodb/bin/ \
 && rm -f /opt/bitnami/common/.spdx-*.spdx /opt/bitnami/mongodb/.spdx-*.spdx /opt/bitnami/.bitnami_components.json \
 && apt-get purge -y -qq curl && apt-get autoremove -y -qq && rm -rf /tmp/* /var/lib/apt/lists/* /var/cache/apt/*
COPY --from=helpers /go/bin/wait-for-port /go/bin/render-template /go/bin/yq /opt/bitnami/common/bin/
USER 1001
