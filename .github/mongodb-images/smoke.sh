#!/usr/bin/env bash
# Backup round trip for the patched MongoDB images: start a server, dump it with each backup image under the user and
# security context templates/mongodb-backup/cronjob.yaml sets, restore the archive and count what came back.
# Usage: smoke.sh OFFICIAL_IMAGE [BITNAMI_IMAGE]. The Bitnami image is amd64 only, so an arm64 run passes one image.
set -euo pipefail

OFFICIAL=$1
BITNAMI=${2:-}
PW=smoke-root-pw
N=100
RUN=p1smoke-$$
DUMPS=$(mktemp -d)
# The backup CronJob's command, which it runs through /bin/sh -c, so the variables and $(date) expand in the container.
# shellcheck disable=SC2016
DUMP='mongodump --username=${MONGODB_ROOT_USER} --password=${MONGODB_ROOT_PASSWORD} --authenticationDatabase=admin \
  --host=${MONGODB_SERVICE_NAME} --port=${MONGODB_PORT_NUMBER} --gzip --archive=${MONGODUMP_DIR}/mongodump-$(date "+%Y-%m-%d-%H-%M").gz'

cleanup() {
  docker ps -aq --filter "name=^$RUN-" | xargs -r docker rm -f >/dev/null
  docker network rm "$RUN" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker network create "$RUN" >/dev/null

mongosh_on() { # image, server, script
  docker run --rm --network "$RUN" --entrypoint mongosh "$1" --quiet --host "$2" -u root -p "$PW" --authenticationDatabase admin --eval "$3"
}

start() { # official|bitnami, image
  local name=$RUN-$1 marker
  if [ "$1" = official ]; then
    # As the chart's selfHosted StatefulSet runs it: uid 999, every capability dropped. The image sets rseq=0, which
    # turns on TCMalloc's per-CPU caches, and mongod refuses to start with those on kernels 6.19 to 7.0.13.
    docker run -d --name "$name" --network "$RUN" --user 999:999 --cap-drop ALL --security-opt no-new-privileges \
      -e GLIBC_TUNABLES=glibc.pthread.rseq=1 \
      -e MONGO_INITDB_ROOT_USERNAME=root -e MONGO_INITDB_ROOT_PASSWORD="$PW" "$2" >/dev/null
    marker='MongoDB init process complete'
  else
    docker run -d --name "$name" --network "$RUN" -e MONGODB_ROOT_PASSWORD="$PW" "$2" >/dev/null
    marker='** Starting MongoDB **'
  fi
  # Both entrypoints run a setup mongod first, and a write it accepts can be cut off when the real one replaces it.
  for _ in $(seq 150); do
    if docker logs "$name" 2>&1 | grep -F "$marker" >/dev/null &&
      [ "$(mongosh_on "$2" "$name" 'db.adminCommand({ping: 1}).ok' 2>/dev/null)" = 1 ]; then
      mongosh_on "$2" "$name" "db.getSiblingDB('smoke').items.insertMany([...Array($N).keys()].map(i => ({i, marker: '$RUN'})))" >/dev/null
      echo "ok $1 server up with $N documents"
      return 0
    fi
    sleep 2
  done
  docker logs "$name" 2>&1 | tail -40
  echo "$1 server never came up" >&2
  return 1
}

round() { # label, server, backup image, uid
  local label=$1 server=$RUN-$2 image=$3 uid=$4 dir file got
  dir=$DUMPS/$label
  mkdir -m 0777 "$dir"
  docker run --rm --network "$RUN" --user "$uid:$uid" --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp \
    -v "$dir:/backup/mongodb" -e MONGODB_ROOT_USER=root -e MONGODB_ROOT_PASSWORD="$PW" -e MONGODB_SERVICE_NAME="$server" \
    -e MONGODB_PORT_NUMBER=27017 -e MONGODUMP_DIR=/backup/mongodb --entrypoint /bin/sh "$image" -c "$DUMP"
  file=$(cd "$dir" && ls mongodump-*.gz)
  [ -s "$dir/$file" ] || { echo "$label: empty archive" >&2; return 1; }
  docker run --rm --network "$RUN" --user "$uid:$uid" --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp \
    -v "$dir:/backup/mongodb:ro" --entrypoint mongorestore "$image" --username=root --password="$PW" --authenticationDatabase=admin \
    --host="$server" --gzip --archive="/backup/mongodb/$file" --nsInclude='smoke.*' --nsFrom='smoke.*' --nsTo="$label.*"
  got=$(mongosh_on "$image" "$server" "db.getSiblingDB('$label').items.countDocuments({marker: '$RUN'})")
  [ "$got" = "$N" ] || { echo "$label: restored $got of $N documents" >&2; return 1; }
  echo "ok $label: $(wc -c <"$dir/$file" | tr -d ' ') byte archive, $got documents restored"
}

start official "$OFFICIAL"
round selfhosted official "$OFFICIAL" 999
if [ -n "$BITNAMI" ]; then
  start bitnami "$BITNAMI"
  round bitnami_default bitnami "$OFFICIAL" 1001
  # mongodbBackup.image: null and the subchart's mongodump CronJob both dump with the Bitnami image itself.
  round bitnami_fallback bitnami "$BITNAMI" 1001
else
  round bitnami_default official "$OFFICIAL" 1001
fi
