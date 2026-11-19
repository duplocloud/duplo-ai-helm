#!/usr/bin/env bash
# Starts the image the way templates/duplo-agent/deployment.yaml runs the dind sidecar, then runs its readiness probe,
# a build and a container through the daemon, which covers buildx, containerd and runc.
# Usage: smoke.sh IMAGE
set -euo pipefail

IMAGE=$1
NAME=dind-smoke-$$
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT

# The sidecar's command and env, with a tmpfs standing in for the dind-socket emptyDir.
docker run -d --name "$NAME" --privileged --tmpfs /var/run/dind -e DOCKER_HOST=unix:///var/run/dind/docker.sock \
  --entrypoint /bin/sh "$IMAGE" -c '
    modprobe ip_tables || true
    modprobe ip6_tables || true
    modprobe nf_tables || true
    modprobe overlay || true
    exec dockerd --host=unix:///var/run/dind/docker.sock --group=1001' >/dev/null

for _ in $(seq 30); do
  if docker exec "$NAME" docker info >/dev/null 2>&1; then
    echo "ok dockerd ready: $(docker exec "$NAME" docker version --format 'client {{.Client.Version}}, server {{.Server.Version}}')"
    break
  fi
  sleep 2
done
docker exec "$NAME" docker info >/dev/null || { docker logs "$NAME" 2>&1 | tail -40; echo "dockerd never came up" >&2; exit 1; }

echo "ok $(docker exec "$NAME" docker buildx version)"
# A scratch image holding the base's static tini, so the build and the run need no registry.
docker exec "$NAME" sh -c 'mkdir /tmp/ctx && cp /usr/local/bin/docker-init /tmp/ctx/init &&
  printf "FROM scratch\nCOPY init /init\n" >/tmp/ctx/Dockerfile && docker build -q -t smoke /tmp/ctx >/dev/null'
echo "ok container ran: $(docker exec "$NAME" docker run --rm smoke /init --version)"
