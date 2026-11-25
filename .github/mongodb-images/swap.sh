#!/usr/bin/env bash
# Upgrade and rollback of the Bitnami-layout server on one volume, the way an image change rolls the subchart's pod:
# PREVIOUS writes, NEW opens the same data, PREVIOUS opens it again, and NEW once more. Then a fresh NEW install with
# the chart's initdb FCV pin, which PREVIOUS has to open too. Every step stops the old server with SIGTERM first.
# Usage: swap.sh NEW PREVIOUS, both Bitnami-layout server images, amd64 only.
set -euo pipefail

NEW=$1
PREVIOUS=$2
PW=swap-root-pw
N=100
RUN=swap-$$
INITDB=$(mktemp -d)
# The same script mongodb.initdbScripts carries in values.yaml.
echo 'db.adminCommand({ setFeatureCompatibilityVersion: "7.0", confirm: true });' >"$INITDB/pin-fcv-7.0.js"
chmod -R a+rX "$INITDB"

cleanup() {
  docker rm -f "$RUN" >/dev/null 2>&1 || true
  docker volume rm "$RUN-a" "$RUN-b" >/dev/null 2>&1 || true
}
trap cleanup EXIT

q() { # script
  docker exec "$RUN" mongosh --quiet -u root -p "$PW" --authenticationDatabase admin --eval "$1"
}

up() { # volume, image, extra docker run args...
  local volume=$1 image=$2
  shift 2
  docker stop -t 30 "$RUN" >/dev/null 2>&1 || true
  docker rm "$RUN" >/dev/null 2>&1 || true
  docker run -d --name "$RUN" -v "$volume:/bitnami/mongodb" -e MONGODB_ROOT_PASSWORD="$PW" "$@" "$image" >/dev/null
  for _ in $(seq 150); do
    if docker logs "$RUN" 2>&1 | grep -F '** Starting MongoDB **' >/dev/null && [ "$(q 'db.adminCommand({ping: 1}).ok' 2>/dev/null)" = 1 ]
    then return 0
    fi
    sleep 2
  done
  docker logs "$RUN" 2>&1 | tail -40
  echo "$image never came up on $volume" >&2
  return 1
}

expect() { # label, version, documents
  local got
  q "db.getSiblingDB('swap').items.insertMany([...Array($N).keys()].map(i => ({i})))" >/dev/null
  got=$(q 'const f = db.adminCommand({getParameter: 1, featureCompatibilityVersion: 1}).featureCompatibilityVersion.version
    print(db.version() + " fcv " + f + " docs " + db.getSiblingDB("swap").items.countDocuments())')
  [ "$got" = "$2 fcv 7.0 docs $3" ] || { echo "$1: want $2 fcv 7.0 docs $3, got $got" >&2; return 1; }
  echo "ok $1: $got"
}

new=$(docker run --rm --entrypoint mongod "$NEW" --version | sed -n 's/^db version v//p')
previous=$(docker run --rm --entrypoint mongod "$PREVIOUS" --version | sed -n 's/^db version v//p')

for v in "$RUN-a" "$RUN-b"; do
  docker volume create "$v" >/dev/null
  docker run --rm -v "$v:/bitnami/mongodb" --user 0 --entrypoint chown "$PREVIOUS" 1001:1001 /bitnami/mongodb
done

up "$RUN-a" "$PREVIOUS"
expect "fresh $previous" "$previous" $((N * 1))
up "$RUN-a" "$NEW"
expect "upgrade in place" "$new" $((N * 2))
up "$RUN-a" "$PREVIOUS"
expect "rollback" "$previous" $((N * 3))
up "$RUN-a" "$NEW"
expect "upgrade again" "$new" $((N * 4))
up "$RUN-b" "$NEW" -v "$INITDB:/docker-entrypoint-initdb.d:ro"
expect "fresh $new with the FCV pin" "$new" $((N * 1))
up "$RUN-b" "$PREVIOUS"
expect "rollback of a fresh install" "$previous" $((N * 2))
