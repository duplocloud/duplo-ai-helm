#!/usr/bin/env bash
# Copies Audit Logs and Langfuse history from the Bitnami ClickHouse volume that chart 0.2.x used
# (data-<release>-clickhouse-shard0-0) into the chart's own ClickHouse. Runs in the import Job
# (templates/clickhouse/import-bitnami-job.yaml) after an upgrade while that volume exists, until a run of it has
# succeeded, and is safe to rerun.
#
# It starts a temporary server on the old volume, listening on localhost only (temp-server.xml), and pushes each
# MergeTree-family table of the `audit` and `langfuse` databases into a staging table on the new server, then moves the
# staged partitions into the live table. Rows the new server already holds are kept. Marker rows in
# default.bitnami_import carry the progress: 'staged' once a table's old rows are all staged, 'done' once they are moved
# in. A rerun skips done tables, finishes moving a staged one without copying it again, and a done ('*', '*') row ends
# the work for good. A table skipped because the new schema has none like it gets a 'skipped' row.
# Views and Langfuse's schema_migrations are never copied: Langfuse's own migrations build its schema.
# The temporary server runs no merges, so the old volume stays as Bitnami left it for a rollback, and rows past a TTL
# are counted and copied like the rest (the live table's own TTL removes them later).
#
# A query that fails stops the run: no answer is ever read from a failed query. Query output is therefore always taken
# with a plain assignment, which set -e checks, never inside an if, a pipeline or a process substitution.
#
# Exit codes: 0 done or nothing to do, 3 refused (the Job does not retry), anything else is retried.
# The image has bash, clickhouse and coreutils, but no grep, sed or awk.
set -euo pipefail
shopt -s inherit_errexit

: "${NEW_HOST:?NEW_HOST is required}"
: "${CLICKHOUSE_USER:?CLICKHOUSE_USER is required}"
: "${CLICKHOUSE_PASSWORD:?CLICKHOUSE_PASSWORD is required}"
NEW_PORT=${NEW_PORT:-9000}
OLD_DATA=${OLD_DATA:-/bitnami-claim/data}
OLD_CLAIM=${OLD_CLAIM:-the Bitnami ClickHouse volume}
NEW_CLAIM=${NEW_CLAIM:-the volume of $NEW_HOST}
LANGFUSE_ENABLED=${LANGFUSE_ENABLED:-false}
# The waits stay inside Helm's and Flux's default 5-minute hook timeout.
LANGFUSE_SCHEMA_WAIT_SECONDS=${LANGFUSE_SCHEMA_WAIT_SECONDS:-180}
LANGFUSE_SCHEMA_SETTLE_SECONDS=${LANGFUSE_SCHEMA_SETTLE_SECONDS:-15}
OLD_SERVER_WAIT_SECONDS=${OLD_SERVER_WAIT_SECONDS:-120}
NEW_SERVER_WAIT_SECONDS=${NEW_SERVER_WAIT_SECONDS:-180}

CONF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=/tmp/clickhouse-import
TEMP_PORT=19000
REFUSED=3
MARKER=default.bitnami_import
STAGE_PREFIX=bitnami_import__

log() { echo "clickhouse-import: $*"; }
refuse() {
  echo "clickhouse-import: $*" >&2
  exit "$REFUSED"
}
# A SQL string literal.
lit() {
  local s=${1//\\/\\\\}
  printf "'%s'" "${s//\'/\\\'}"
}
# A SQL identifier.
ident() { printf '`%s`' "${1//\`/\\\`}"; }

# Neither client reads stdin: with one attached, clickhouse-client waits on it for INSERT data.
new() {
  clickhouse-client --host "$NEW_HOST" --port "$NEW_PORT" --user "$CLICKHOUSE_USER" --password "$CLICKHOUSE_PASSWORD" "$@" \
    </dev/null
}
old() { clickhouse-client --host 127.0.0.1 --port "$TEMP_PORT" --user default --password '' "$@" </dev/null; }
# push_old <query> - runs a query on the temporary server whose text carries the new server's password (the copy into
# remote()). On an error clickhouse-client repeats the whole query, so its error output is printed with the password,
# raw and as a SQL literal, masked. A failed query still stops the run.
push_old() {
  local rc=0 err quoted
  old -q "$1" 2>"$WORK/push.err" || rc=$?
  err=$(cat "$WORK/push.err")
  rm -f "$WORK/push.err"
  if [ -n "$err" ]; then
    quoted=$(lit "$CLICKHOUSE_PASSWORD")
    quoted=${quoted:1:${#quoted}-2}
    err=${err//"$quoted"/[password hidden]}
    printf '%s\n' "${err//"$CLICKHOUSE_PASSWORD"/[password hidden]}" >&2
  fi
  return "$rc"
}
# rows <array> <command...> - runs a query command and puts its output lines in the array. Call it as a statement of its
# own, so a failed query stops the run.
rows() {
  local -n _rows=$1
  local _out
  shift
  _out=$("$@")
  _rows=()
  if [ -n "$_out" ]; then mapfile -t _rows <<<"$_out"; fi
}

TEMP_PID=
stop_temp() {
  if [ -n "$TEMP_PID" ] && kill -0 "$TEMP_PID" 2>/dev/null; then
    kill -TERM "$TEMP_PID"
    wait "$TEMP_PID" || true
  fi
}
trap stop_temp EXIT

[ -d "$OLD_DATA/store" ] || [ -d "$OLD_DATA/metadata" ] ||
  refuse "$OLD_CLAIM has no ClickHouse data folder at $OLD_DATA. Nothing was copied. If the volume is empty on purpose," \
    "set clickhouse.migrateFromBitnami=false and upgrade again."
log "old data $OLD_DATA on $OLD_CLAIM: owner $(stat -c '%u:%g mode %a' "$OLD_DATA")"

# The chart's own server must answer. It may still be starting after the upgrade; one whose claim is Pending never does.
waited=0
until new_err=$(new -q 'SELECT 1' 2>&1 >/dev/null); do
  if [ "$waited" -ge "$NEW_SERVER_WAIT_SECONDS" ]; then
    echo "clickhouse-import: $NEW_HOST did not answer in ${NEW_SERVER_WAIT_SECONDS}s: ${new_err##*$'\n'}" >&2
    echo "clickhouse-import: the import needs the chart's ClickHouse running. Check its pod and that $NEW_CLAIM is" \
      "Bound (kubectl get pod,pvc). For a claim that stays Pending, see \"ClickHouse claim left Pending by 1.0.0\" in" \
      "the chart README, then upgrade again. Nothing was copied, and $OLD_CLAIM is unchanged." >&2
    exit 1
  fi
  sleep 5
  waited=$((waited + 5))
done

new -q "CREATE TABLE IF NOT EXISTS $MARKER (database String, table String, rows UInt64, state LowCardinality(String),
  finished DateTime DEFAULT now()) ENGINE = MergeTree ORDER BY (database, table)"
# mark <db> <table> <rows> <staged|done|skipped>
mark() { new -q "INSERT INTO $MARKER (database, table, rows, state) VALUES ($(lit "$1"), $(lit "$2"), $3, $(lit "$4"))"; }
# marked <db> <table> <staged|done> - prints the rows of the newest such marker, or nothing.
marked() {
  new -q "SELECT rows FROM $MARKER WHERE database = $(lit "$1") AND table = $(lit "$2") AND state = $(lit "$3")
    ORDER BY finished DESC LIMIT 1"
}
finished=$(marked '*' '*' done)
if [ -n "$finished" ]; then
  log "already imported from $OLD_CLAIM. Nothing to do."
  exit 0
fi

# Starts the temporary server on the old data folder and waits until it answers. Helm starts this Job right after it
# deletes the Bitnami StatefulSet, so on the same node the Bitnami server can still be shutting down on that folder.
# ClickHouse's lock on it keeps a second server off, and this waits for the first one to stop.
start_temp() {
  local waited=0 out
  mkdir -p "$WORK"
  while :; do
    : >"$WORK/server.err.log"
    clickhouse server --config-file="$CONF_DIR/temp-server.xml" -- --path="$OLD_DATA/" >"$WORK/server.out" 2>&1 &
    TEMP_PID=$!
    for _ in $(seq 1 120); do
      if old -q 'SELECT 1' >/dev/null 2>&1; then return 0; fi
      if ! kill -0 "$TEMP_PID" 2>/dev/null; then break; fi
      sleep 2
    done
    if kill -0 "$TEMP_PID" 2>/dev/null; then
      echo "clickhouse-import: the temporary server on $OLD_CLAIM did not answer within 240s." >&2
      exit 1
    fi
    wait "$TEMP_PID" 2>/dev/null || true
    out=$(cat "$WORK/server.err.log" "$WORK/server.out" 2>/dev/null || true)
    if [[ "$out" == *"Another server instance in same directory is already running"* ]] &&
      [ "$waited" -lt "$OLD_SERVER_WAIT_SECONDS" ]; then
      if [ "$waited" = 0 ]; then
        log "the Bitnami server is still running on $OLD_CLAIM; waiting up to ${OLD_SERVER_WAIT_SECONDS}s for it to stop"
      fi
      sleep 5
      waited=$((waited + 5))
      continue
    fi
    echo "clickhouse-import: the temporary server on $OLD_CLAIM stopped:" >&2
    tail -n 20 "$WORK/server.err.log" "$WORK/server.out" >&2 2>/dev/null || true
    exit 1
  done
}
start_temp
# temp-server.xml already keeps merges from being scheduled; this also stops mutations and any table that overrides those
# settings.
old -q "SYSTEM STOP MERGES"
old -q "SYSTEM STOP TTL MERGES"
log "temporary server on $OLD_CLAIM is up ($(old -q 'SELECT version()'))"

# The Langfuse schema version the old server ran: golang-migrate appends a row per step, the newest by sequence counts.
latest_migration() { # latest_migration <old|new> -> "<version> <dirty> <sequence>", or nothing
  local has
  has=$("$1" -q "EXISTS TABLE langfuse.schema_migrations")
  if [ "$has" = 1 ]; then
    "$1" -q "SELECT version, dirty, sequence FROM langfuse.schema_migrations ORDER BY sequence DESC LIMIT 1 FORMAT TSV"
  fi
}
old_migration=$(latest_migration old)
OLD_LANGFUSE_VERSION=${old_migration%%$'\t'*}
OLD_LANGFUSE_VERSION=${OLD_LANGFUSE_VERSION:-0}

# Prints "ready <sequence>" when Langfuse's migrations on the new server have reached the old server's version with a
# clean newest step, otherwise "waiting <what for>".
langfuse_schema_state() {
  local latest version dirty sequence
  latest=$(latest_migration new)
  if [ -z "$latest" ]; then
    echo "waiting for Langfuse to start its migrations"
    return
  fi
  read -r version dirty sequence <<<"$latest"
  if [ "$dirty" != 0 ]; then
    echo "waiting for Langfuse migration $version, which has not finished"
  elif [ "$version" -lt "$OLD_LANGFUSE_VERSION" ]; then
    echo "waiting for Langfuse migrations to reach version $OLD_LANGFUSE_VERSION (now $version)"
  else
    echo "ready $sequence"
  fi
}

# Prints "ready" once the schema is ready and no new migration step has come for LANGFUSE_SCHEMA_SETTLE_SECONDS, or
# "timeout <what it was waiting for>" after LANGFUSE_SCHEMA_WAIT_SECONDS. Run it as $(...): it logs nothing.
wait_langfuse_schema() {
  local waited=0 state settled=""
  while :; do
    state=$(langfuse_schema_state)
    if [[ "$state" == ready* ]]; then
      if [ "$state" = "$settled" ]; then
        echo ready
        return
      fi
      settled=$state
      sleep "$LANGFUSE_SCHEMA_SETTLE_SECONDS"
      waited=$((waited + LANGFUSE_SCHEMA_SETTLE_SECONDS))
      continue
    fi
    settled=""
    if [ "$waited" -ge "$LANGFUSE_SCHEMA_WAIT_SECONDS" ]; then
      echo "timeout ${state#waiting }"
      return
    fi
    sleep 5
    waited=$((waited + 5))
  done
}

# Columns a table can be written to, in table order.
writable_columns() { # writable_columns <old|new> <db> <table>
  "$1" -q "SELECT name FROM system.columns WHERE database = $(lit "$2") AND table = $(lit "$3")
    AND default_kind NOT IN ('MATERIALIZED', 'ALIAS', 'EPHEMERAL') ORDER BY position"
}

copy_table() { # copy_table <db> <table>
  local db=$1 t=$2 stage="${STAGE_PREFIX}$2" engine old_rows staged cols="" c
  local -a old_cols new_cols
  local -A in_old=()
  old_rows=$(marked "$db" "$t" staged)
  if [ -n "$old_rows" ]; then
    # A run that staged every old row stopped while moving them in. Whatever is still staged has not been moved.
    log "resume $db.$t: its old rows are staged; moving in the rest"
    move_staged "$db" "$t" "$old_rows"
    return
  fi
  rows old_cols writable_columns old "$db" "$t"
  rows new_cols writable_columns new "$db" "$t"
  for c in "${old_cols[@]}"; do in_old[$c]=1; done
  for c in "${new_cols[@]}"; do
    if [ -n "${in_old[$c]:-}" ]; then cols+="${cols:+, }$(ident "$c")"; fi
  done
  if [ -z "$cols" ]; then
    log "skip $db.$t: it shares no columns with the new table"
    return
  fi
  engine=$(new -q "SELECT engine FROM system.tables WHERE database = $(lit "$db") AND name = $(lit "$t")")
  old_rows=$(old -q "SELECT count() FROM $(ident "$db").$(ident "$t")")

  new -q "DROP TABLE IF EXISTS $(ident "$db").$(ident "$stage") SYNC"
  new -q "CREATE TABLE $(ident "$db").$(ident "$stage") AS $(ident "$db").$(ident "$t")"
  # The staging table takes the live table's TTL. A TTL merge right after the insert would drop old rows past it before
  # they are counted and moved.
  new -q "SYSTEM STOP TTL MERGES $(ident "$db").$(ident "$stage")"
  push_old "INSERT INTO FUNCTION remote($(lit "$NEW_HOST:$NEW_PORT"), $(lit "$db"), $(lit "$stage"),
      $(lit "$CLICKHOUSE_USER"), $(lit "$CLICKHOUSE_PASSWORD")) ($cols)
    SELECT $cols FROM $(ident "$db").$(ident "$t")"
  staged=$(new -q "SELECT count() FROM $(ident "$db").$(ident "$stage")")
  # Replacing and Aggregating engines may merge rows while staged. A plain MergeTree must match exactly.
  if [ "$engine" = MergeTree ] && [ "$staged" != "$old_rows" ]; then
    echo "clickhouse-import: staged $staged of $old_rows rows of $db.$t. Retrying from the start of this table." >&2
    exit 1
  fi
  mark "$db" "$t" "$old_rows" staged
  move_staged "$db" "$t" "$old_rows"
}

# move_staged <db> <table> <rows> - moves each staged partition into the live table, one atomic move per partition,
# then drops the staging table and marks the table done. A staging table that is gone was moved and dropped already.
move_staged() {
  local db=$1 t=$2 n=$3 stage="${STAGE_PREFIX}$2" p exists
  local -a partitions
  exists=$(new -q "EXISTS TABLE $(ident "$db").$(ident "$stage")")
  if [ "$exists" = 1 ]; then
    rows partitions new -q "SELECT DISTINCT partition_id FROM system.parts
      WHERE database = $(lit "$db") AND table = $(lit "$stage") AND active"
    for p in "${partitions[@]}"; do
      new -q "ALTER TABLE $(ident "$db").$(ident "$stage") MOVE PARTITION ID $(lit "$p") TO TABLE $(ident "$db").$(ident "$t")"
    done
    new -q "DROP TABLE $(ident "$db").$(ident "$stage") SYNC"
  fi
  mark "$db" "$t" "$n" done
  log "imported $db.$t: $n rows"
}

skipped=0
for db in audit langfuse; do
  rows tables old -q "SELECT name FROM system.tables WHERE database = $(lit "$db") AND engine LIKE '%MergeTree'
    AND name != 'schema_migrations' AND NOT startsWith(name, $(lit "$STAGE_PREFIX")) ORDER BY name"
  todo=()
  for t in "${tables[@]}"; do
    finished=$(marked "$db" "$t" done)
    if [ -n "$finished" ]; then log "already imported $db.$t"; else todo+=("$t"); fi
  done
  [ "${#todo[@]}" -gt 0 ] || continue

  if [ "$db" = langfuse ]; then
    if [ "$LANGFUSE_ENABLED" = true ]; then
      schema=$(wait_langfuse_schema)
      if [ "$schema" != ready ]; then
        refuse "Langfuse has not built its ClickHouse tables after ${LANGFUSE_SCHEMA_WAIT_SECONDS}s (${schema#timeout })," \
          "so its history cannot be copied yet. Audit Logs history is done. Restart Langfuse web" \
          "(kubectl rollout restart deployment/<release>-langfuse-stack-web), wait for it to be ready, then rerun the upgrade."
      fi
    else
      schema=$(langfuse_schema_state)
    fi
    if [ "$LANGFUSE_ENABLED" != true ] && [[ "$schema" != ready* ]]; then
      log "skip database langfuse: Langfuse is off and has no tables here. Its history stays on $OLD_CLAIM," \
        "and this import runs again on the next upgrade."
      skipped=1
      continue
    fi
  fi

  # The copy writes about what the old parts hold, compressed the same way. Keep a fifth spare. A staged table already
  # holds its space.
  names="''"
  for t in "${todo[@]}"; do
    staged_rows=$(marked "$db" "$t" staged)
    if [ -z "$staged_rows" ]; then names+=", $(lit "$t")"; fi
  done
  need=$(old -q "SELECT sum(bytes_on_disk) * 12 / 10 FROM system.parts
    WHERE active AND database = $(lit "$db") AND table IN ($names) FORMAT TSV")
  need=${need%%.*}
  free=$(new -q "SELECT free_space FROM system.disks WHERE name = 'default'")
  if [ "$need" -gt "$free" ]; then
    refuse "$NEW_HOST has $((free / 1048576))Mi free, short of the $((need / 1048576))Mi the $db history needs." \
      "Grow $NEW_CLAIM (kubectl patch pvc; its StorageClass must allow volume expansion) and upgrade again, or set" \
      "clickhouse.migrateFromBitnami=false and copy the data by hand." \
      "Nothing of $db was copied, and $OLD_CLAIM is unchanged."
  fi

  for t in "${todo[@]}"; do
    exists=$(new -q "EXISTS TABLE $(ident "$db").$(ident "$t")")
    if [ "$exists" = 0 ]; then
      if [ "$db" = audit ]; then
        ddl=$(old -q "SELECT create_table_query FROM system.tables WHERE database = 'audit' AND name = $(lit "$t")
          FORMAT TSVRaw")
        new -q "$ddl"
        log "created audit.$t from its old definition"
      else
        mark "$db" "$t" 0 skipped
        log "skip langfuse.$t: the new Langfuse schema has no such table"
        continue
      fi
    fi
    copy_table "$db" "$t"
  done
done

if [ "$skipped" = 0 ]; then
  mark '*' '*' 0 done
  log "done. $OLD_CLAIM is kept; delete it by hand once the history looks right."
else
  log "done for now. A skipped database is copied on a later upgrade."
fi
