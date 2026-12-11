#!/usr/bin/env bash
# Runs files/clickhouse-import/import.sh against real ClickHouse servers in Docker, the way the chart's import Job runs it
# (templates/clickhouse/import-bitnami-job.yaml): an old Bitnami 25.7 volume mounted at /bitnami-claim, the chart's
# ClickHouse image as uid 1001, and a new server reached by name. Each case starts from a copy of one seeded Bitnami
# volume, so cases do not depend on each other.
#
# Usage: ./scripts/test-clickhouse-import.sh            (needs docker and helm; pulls the two images)
#        IMPORT_TEST_LOGS=<dir> keeps each import run's log in <dir>.
set -euo pipefail

CHART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FILES="$CHART_DIR/files/clickhouse-import"

# A missing file would make docker create an empty directory in its place, on the host.
for f in import.sh temp-server.xml temp-users.xml; do
  [ -f "$FILES/$f" ] || { echo "  FAIL  files/clickhouse-import/$f is missing" >&2; exit 1; }
done

OLD_IMAGE=quay.io/duplocloud/langfuse-clickhouse:25.7.5-debian-12-r0
# The image the chart pins for its own ClickHouse, read from the render so this test follows values.yaml.
NEW_IMAGE=$(helm template t "$CHART_DIR" --set secrets.existingSecret=x --set backend.persistence.storageClass=standard \
  --show-only templates/clickhouse/statefulset.yaml | sed -n 's/^[[:space:]]*image:[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p')
[ -n "$NEW_IMAGE" ] || { echo "could not read the ClickHouse image from the chart" >&2; exit 2; }

PW=import-test-pw
ID="chimp$$"
NET="$ID-net"
WORK="$(mktemp -d)"
failures=0

# Everything this run creates is named "$ID-...". Volumes are made inside $(...), so they are found by name, not kept in
# a list.
cleanup() {
  local c v
  for c in $(docker ps -aq --filter "name=^$ID-"); do docker rm -f "$c" >/dev/null 2>&1 || true; done
  for v in $(docker volume ls -q --filter "name=^$ID-"); do docker volume rm -f "$v" >/dev/null 2>&1 || true; done
  docker network rm "$NET" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { printf '  ok    %s\n' "$1"; }
fail() {
  printf '  FAIL  %s\n' "$1"
  [ $# -gt 1 ] && printf '        %s\n' "$2"
  failures=$((failures + 1))
}
# check <name> <actual> <expected>
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi; }
# check_log <name> <log file> <text>
check_log() {
  if [ -f "$2" ] && [[ "$(cat "$2")" == *"$3"* ]]; then pass "$1"; else fail "$1" "log lacks '$3'"; fi
}

new_volume() { docker volume create "$ID-$1" >/dev/null; echo "$ID-$1"; }
copy_volume() { # copy_volume <from> <to-suffix> -> prints the new volume name
  local to
  to=$(new_volume "$2")
  docker run --rm -v "$1":/src:ro -v "$to":/dst alpine sh -c 'cp -a /src/. /dst/'
  echo "$to"
}

wait_ready() { # wait_ready <container>
  local i
  for i in $(seq 1 60); do
    if docker exec "$1" clickhouse-client --user audit --password "$PW" -q 'SELECT 1' >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  docker logs "$1" 2>&1 | tail -20 >&2
  echo "$1 did not become ready" >&2
  return 1
}

# q <container> <sql> - runs SQL as the audit user and prints the result. No stdin: with one attached, the client waits
# on it for INSERT data.
q() { docker exec "$1" clickhouse-client --user audit --password "$PW" --multiquery -q "$2" </dev/null; }

start_old() { # start_old <name> <volume> [extra docker args...]
  local name=$1 vol=$2
  shift 2
  docker run -d --name "$name" --network "$NET" -e CLICKHOUSE_ADMIN_USER=audit -e CLICKHOUSE_ADMIN_PASSWORD="$PW" \
    -v "$vol":/bitnami/clickhouse "$@" "$OLD_IMAGE" >/dev/null
  wait_ready "$name"
}

# What the kubelet does to the volume each time the Bitnami pod mounts it (fsGroup 1001, fsGroupChangePolicy Always).
# Every real Bitnami volume looks like this, so the import runs against it the way it will on a cluster.
fsgroup_volume() {
  docker run --rm -v "$1":/v alpine sh -c 'chgrp -R 1001 /v && chmod -R g+rwX /v && find /v -type d -exec chmod g+s {} +'
}

stop() { docker stop -t 30 "$1" >/dev/null; docker rm -f "$1" >/dev/null; }

# start_new <name> [extra docker args...]. It first removes the new servers of earlier cases: no case uses another's, and
# a dozen ClickHouse servers at once run Docker out of memory, which kills them mid-case.
start_new() {
  local name=$1 c
  shift
  for c in $(docker ps -aq --filter "name=^$ID-new"); do docker rm -f "$c" >/dev/null; done
  docker run -d --name "$name" --network "$NET" --user 1001:1001 -e CLICKHOUSE_USER=audit -e CLICKHOUSE_PASSWORD="$PW" \
    -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 "$@" "$NEW_IMAGE" >/dev/null
  wait_ready "$name"
  q "$name" 'CREATE DATABASE IF NOT EXISTS audit; CREATE DATABASE IF NOT EXISTS langfuse'
}

# The audit table as the backend creates it (copied from a live 1.0.0 server).
AUDIT_DDL="CREATE TABLE audit.audit_events (\`EventId\` String, \`RequestId\` String, \`EventType\` String,
  \`Timestamp\` DateTime64(3, 'UTC'), \`EffectiveEmail\` String, \`AuthenticatedEmail\` String, \`WorkspaceId\` String,
  \`IsAdmin\` UInt8, \`OnBehalfOf\` String, \`Method\` Nullable(String), \`Path\` Nullable(String),
  \`StatusCode\` Nullable(Int32), \`ElapsedMs\` Nullable(Int64), \`QueryString\` Nullable(String),
  \`AdditionalHeaders\` Nullable(String), \`HubName\` Nullable(String), \`HubMethod\` Nullable(String),
  \`ConnectionId\` Nullable(String), \`DisconnectReason\` Nullable(String), \`DisconnectError\` Nullable(String),
  \`ActionName\` Nullable(String), \`Payload\` Nullable(String))
  ENGINE = MergeTree PARTITION BY toYYYYMM(Timestamp) ORDER BY (WorkspaceId, Timestamp)
  TTL toDateTime(Timestamp) + toIntervalDay(90)"
# audit_rows <prefix> <count> <first age in days> <payload expression>
audit_rows() {
  echo "INSERT INTO audit.audit_events (EventId, EventType, Timestamp, WorkspaceId, Payload)
    SELECT concat('$1', toString(number)), 'http', now64(3) - toIntervalHour(number % (24 * 80)) - toIntervalDay($3),
      'ws', $4 FROM numbers($2)"
}
TRACES_COLUMNS="id String, timestamp DateTime64(3), name String, user_id Nullable(String), project_id String,
  event_ts DateTime64(3), is_deleted UInt8"
TRACES_ENGINE="ENGINE = ReplacingMergeTree(event_ts, is_deleted) PARTITION BY toYYYYMM(timestamp)
  ORDER BY (project_id, toDate(timestamp), id)"
MIGRATIONS_DDL="CREATE TABLE langfuse.schema_migrations (version Int64, dirty UInt8, sequence UInt64)
  ENGINE = MergeTree ORDER BY sequence"

seed_old() { # seed_old <volume> <payload expression>
  start_old "$ID-seed" "$1"
  q "$ID-seed" "CREATE DATABASE IF NOT EXISTS audit; CREATE DATABASE IF NOT EXISTS langfuse;
    $AUDIT_DDL; $(audit_rows old 5000 1 "$2");
    $MIGRATIONS_DDL; INSERT INTO langfuse.schema_migrations VALUES (30, 0, 1);
    CREATE TABLE langfuse.traces ($TRACES_COLUMNS) $TRACES_ENGINE; SYSTEM STOP MERGES langfuse.traces;
    $(for b in 0 1 2; do
      echo "INSERT INTO langfuse.traces SELECT toString(number), now64(3) - toIntervalDay(number % 60), 'trace', NULL,
        'default', now64(3), 0 FROM numbers($((b * 1000)), 1000);"
    done)
    CREATE TABLE langfuse.legacy_only (id UInt64) ENGINE = MergeTree ORDER BY id;
    INSERT INTO langfuse.legacy_only SELECT number FROM numbers(10);
    CREATE VIEW langfuse.analytics_traces AS SELECT project_id, count() AS n FROM langfuse.traces GROUP BY project_id"
  stop "$ID-seed"
  fsgroup_volume "$1"
}

# The schema Langfuse's migrations leave on the new server: newer than the old one, with one more traces column.
new_langfuse_schema() {
  q "$1" "$MIGRATIONS_DDL; INSERT INTO langfuse.schema_migrations VALUES (35, 0, 1);
    CREATE TABLE langfuse.traces ($TRACES_COLUMNS, extra_col UInt8 DEFAULT 0) $TRACES_ENGINE"
}
new_audit_rows() { q "$1" "$AUDIT_DDL; $(audit_rows new 100 0 "'p'")"; }

# run_import <log name> <old volume> <new host> [docker -e args...]; sets RC, LOG
run_import() {
  local name=$1 vol=$2 host=$3
  shift 3
  LOG="${IMPORT_TEST_LOGS:-$WORK}/$name.log"
  RC=0
  docker run --rm --name "$ID-import" --network "$NET" --user 1001:1001 --tmpfs /tmp:rw,uid=1001,gid=1001 \
    -v "$vol":/bitnami-claim \
    -v "$FILES/import.sh":/opt/clickhouse-import/import.sh:ro \
    -v "$FILES/temp-server.xml":/opt/clickhouse-import/temp-server.xml:ro \
    -v "$FILES/temp-users.xml":/opt/clickhouse-import/temp-users.xml:ro \
    -e NEW_HOST="$host" -e CLICKHOUSE_USER=audit -e CLICKHOUSE_PASSWORD="$PW" -e OLD_CLAIM=data-test-clickhouse-shard0-0 \
    -e LANGFUSE_ENABLED=true -e LANGFUSE_SCHEMA_WAIT_SECONDS=5 -e LANGFUSE_SCHEMA_SETTLE_SECONDS=1 "$@" \
    --entrypoint bash "$NEW_IMAGE" /opt/clickhouse-import/import.sh > "$LOG" 2>&1 || RC=$?
}

count() { q "$1" "SELECT count() FROM $2"; }
# part_names <volume>: every data part folder on a Bitnami volume, read without a server.
part_names() { docker run --rm -v "$1":/v:ro alpine sh -c 'cd /v/data/store && ls -d */*/*_*_*_* | sort'; }
# A test-only clickhouse-client for run_import: it fails any query that contains $FAULT_QUERY and runs the real client
# otherwise. Mount it with "${FAULT[@]}" -e FAULT_QUERY=<text>. Like the real client in non-interactive mode, its error
# repeats the full query text.
mkdir -p "$WORK/fault"
cat > "$WORK/fault/clickhouse-client" <<'SH'
#!/bin/bash
for a in "$@"; do
  if [[ -n "${FAULT_QUERY:-}" && "$a" == *"$FAULT_QUERY"* ]]; then
    echo "Code: 210. DB::NetException: injected failure for: $FAULT_QUERY. (NETWORK_ERROR) (query: $a)" >&2
    exit 210
  fi
done
exec /usr/bin/clickhouse-client "$@"
SH
chmod 755 "$WORK" "$WORK/fault" "$WORK/fault/clickhouse-client"
FAULT=(-v "$WORK/fault":/opt/fault:ro -e PATH=/opt/fault:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin)
staging_tables() { q "$1" "SELECT count() FROM system.tables WHERE name LIKE 'bitnami\\_import\\_\\_%'"; }
# The import's marker table: a 'staged' row once a table's old rows are all staged, a 'done' row once they are moved in.
MARKER_DDL="CREATE TABLE IF NOT EXISTS default.bitnami_import (database String, table String, rows UInt64,
  state LowCardinality(String), finished DateTime DEFAULT now()) ENGINE = MergeTree ORDER BY (database, table)"
marker() {
  q "$1" "SELECT count() FROM default.bitnami_import WHERE database = '$2' AND table = '$3' AND state = 'done'" \
    2>/dev/null || echo 0
}

docker network create "$NET" >/dev/null
GOLDEN=$(new_volume golden)
seed_old "$GOLDEN" "'p'"

echo "case: import_copies_and_keeps_new_rows"
OLD1=$(copy_volume "$GOLDEN" old1)
start_new "$ID-new1"
new_audit_rows "$ID-new1"
new_langfuse_schema "$ID-new1"
parts_before=$(part_names "$OLD1")
run_import import1 "$OLD1" "$ID-new1"
check "import exits 0" "$RC" 0
check "audit keeps the 100 new rows and gains the 5000 old ones" "$(count "$ID-new1" audit.audit_events)" 5100
check "traces imported" "$(count "$ID-new1" langfuse.traces)" 3000
check "schema_migrations is not copied" "$(count "$ID-new1" langfuse.schema_migrations)" 1
check "a table the new schema lacks is not created" \
  "$(q "$ID-new1" "SELECT count() FROM system.tables WHERE database = 'langfuse' AND name = 'legacy_only'")" 0
check "views are not copied" \
  "$(q "$ID-new1" "SELECT count() FROM system.tables WHERE database = 'langfuse' AND name = 'analytics_traces'")" 0
check_log "the skipped table is logged" "$LOG" "skip langfuse.legacy_only"
check "no staging table is left" "$(staging_tables "$ID-new1")" 0
check "audit marker" "$(marker "$ID-new1" audit audit_events)" 1
check "traces marker" "$(marker "$ID-new1" langfuse traces)" 1
check "completion marker" "$(marker "$ID-new1" '*' '*')" 1
check "the skipped table leaves a marker" "$(q "$ID-new1" "SELECT count() FROM default.bitnami_import
  WHERE database = 'langfuse' AND table = 'legacy_only' AND state = 'skipped'")" 1
# The old claim is the rollback copy: the temporary server must not merge (or TTL-delete) its parts.
check "the old claim's parts are untouched" "$(part_names "$OLD1")" "$parts_before"

echo "case: rerun_is_noop"
run_import import1-rerun "$OLD1" "$ID-new1"
check "rerun exits 0" "$RC" 0
check_log "rerun says already imported" "$LOG" "already imported"
check "audit unchanged on rerun" "$(count "$ID-new1" audit.audit_events)" 5100
check "traces unchanged on rerun" "$(count "$ID-new1" langfuse.traces)" 3000

echo "case: rollback_bitnami_still_opens"
fsgroup_volume "$OLD1"
# Group 1001 is what fsGroup adds on a cluster. Group 0 lets the image write its own config folder, which is an emptyDir
# there.
start_old "$ID-rollback" "$OLD1" --user 1001:0 --group-add 1001
check "Bitnami 25.7 still serves the old audit rows" "$(count "$ID-rollback" audit.audit_events)" 5000
check "Bitnami 25.7 still serves the old traces" "$(count "$ID-rollback" langfuse.traces)" 3000
stop "$ID-rollback"

echo "case: stale_staging_table_is_replaced"
OLD2=$(copy_volume "$GOLDEN" old2)
start_new "$ID-new2"
new_audit_rows "$ID-new2"
new_langfuse_schema "$ID-new2"
q "$ID-new2" "CREATE TABLE audit.bitnami_import__audit_events AS audit.audit_events;
  $(audit_rows junk 50 0 "'junk'" | sed 's/INTO audit.audit_events/INTO audit.bitnami_import__audit_events/')"
run_import import2 "$OLD2" "$ID-new2"
check "import exits 0 over a stale staging table" "$RC" 0
check "the stale staging rows are not imported" "$(count "$ID-new2" audit.audit_events)" 5100

echo "case: interrupted_move_resumes"
# What a Job killed while moving partitions leaves (Helm timed out and the next upgrade replaced it): the old rows all
# staged and marked staged, and one partition already moved into the live table. Copying the table again would add that
# partition twice.
OLD7=$(copy_volume "$GOLDEN" old7)
start_new "$ID-new7"
new_audit_rows "$ID-new7"
new_langfuse_schema "$ID-new7"
q "$ID-new7" "$MARKER_DDL; CREATE TABLE audit.bitnami_import__audit_events AS audit.audit_events;
  $(audit_rows old 5000 1 "'p'" | sed 's/INTO audit.audit_events/INTO audit.bitnami_import__audit_events/');
  INSERT INTO default.bitnami_import (database, table, rows, state) VALUES ('audit', 'audit_events', 5000, 'staged')"
first=$(q "$ID-new7" "SELECT min(partition_id) FROM system.parts
  WHERE database = 'audit' AND table = 'bitnami_import__audit_events' AND active")
q "$ID-new7" "ALTER TABLE audit.bitnami_import__audit_events MOVE PARTITION ID '$first' TO TABLE audit.audit_events"
check "a partition was moved before the interruption" \
  "$(q "$ID-new7" "SELECT count() > 100 FROM audit.audit_events")" 1
run_import import7 "$OLD7" "$ID-new7"
check "import exits 0 after an interrupted move" "$RC" 0
check_log "the resume is logged" "$LOG" "resume audit.audit_events"
check "the staged rows land once" "$(count "$ID-new7" audit.audit_events)" 5100
check "traces are imported after the resume" "$(count "$ID-new7" langfuse.traces)" 3000
check "no staging table is left after the resume" "$(staging_tables "$ID-new7")" 0
check "audit is marked done after the resume" "$(marker "$ID-new7" audit audit_events)" 1

echo "case: bitnami_still_stopping_waits"
# Helm starts the Job right after it deletes the Bitnami StatefulSet. On the same node the Job can mount the claim while
# the Bitnami server is still shutting down on it. ClickHouse's lock on the data folder keeps a second server off it, so
# the import waits for the old one to stop instead of failing.
OLD8=$(copy_volume "$GOLDEN" old8)
start_new "$ID-new8"
new_audit_rows "$ID-new8"
new_langfuse_schema "$ID-new8"
start_old "$ID-old8" "$OLD8" --user 1001:0 --group-add 1001
(
  sleep 25
  stop "$ID-old8"
) &
stopper=$!
run_import import8 "$OLD8" "$ID-new8" -e OLD_SERVER_WAIT_SECONDS=180
wait "$stopper"
check "import exits 0 once the Bitnami server stops" "$RC" 0
check_log "the wait is logged" "$LOG" "still running on"
check "audit is imported after the wait" "$(count "$ID-new8" audit.audit_events)" 5100
check "traces are imported after the wait" "$(count "$ID-new8" langfuse.traces)" 3000

echo "case: expired_rows_copy_cleanly"
# Audit rows past the 90-day TTL. A staging table created AS the live one has that TTL, and ClickHouse drops such rows
# in a merge right after the insert, so the staged count fell short and every attempt failed.
EXPIRED=$(new_volume expired)
start_old "$ID-seed" "$EXPIRED"
q "$ID-seed" "CREATE DATABASE IF NOT EXISTS audit; CREATE DATABASE IF NOT EXISTS langfuse; $AUDIT_DDL;
  SYSTEM STOP TTL MERGES audit.audit_events; $(audit_rows old 5000 1 "'p'"); $(audit_rows aged 500 100 "'p'")"
check "the old server keeps the 500 expired rows" "$(count "$ID-seed" audit.audit_events)" 5500
stop "$ID-seed"
fsgroup_volume "$EXPIRED"
start_new "$ID-new9"
new_audit_rows "$ID-new9"
# So the count below is the copy's, not what the live table's own TTL left of it.
q "$ID-new9" "SYSTEM STOP TTL MERGES audit.audit_events"
parts_before=$(part_names "$EXPIRED")
run_import import9 "$EXPIRED" "$ID-new9" -e LANGFUSE_ENABLED=false
check "import exits 0 with rows past the TTL" "$RC" 0
check "every old row is copied" "$(count "$ID-new9" audit.audit_events)" 5600
# Expired rows are what a merge on the old volume would act on first.
check "the old claim's parts are untouched by a TTL merge" "$(part_names "$EXPIRED")" "$parts_before"

echo "case: langfuse_mid_migration_waits"
# Langfuse has run its first migration and not yet built traces. The import must wait, not skip traces for good.
OLD10=$(copy_volume "$GOLDEN" old10)
start_new "$ID-new10"
new_audit_rows "$ID-new10"
q "$ID-new10" "$MIGRATIONS_DDL; INSERT INTO langfuse.schema_migrations VALUES (1, 0, 1)"
run_import import10 "$OLD10" "$ID-new10"
check "import refuses (3) while Langfuse is behind the old schema" "$RC" 3
check "no completion marker while Langfuse is behind" "$(marker "$ID-new10" '*' '*')" 0
q "$ID-new10" "INSERT INTO langfuse.schema_migrations VALUES (35, 1, 2), (35, 0, 3);
  CREATE TABLE langfuse.traces ($TRACES_COLUMNS, extra_col UInt8 DEFAULT 0) $TRACES_ENGINE"
run_import import10-retry "$OLD10" "$ID-new10"
check "the retry exits 0 once Langfuse caught up" "$RC" 0
check "the retry imports the traces" "$(count "$ID-new10" langfuse.traces)" 3000

echo "case: failed_query_never_marks_done"
# A query that fails must stop the run, never read as an empty answer.
OLD11=$(copy_volume "$GOLDEN" old11)
start_new "$ID-new11"
new_audit_rows "$ID-new11"
new_langfuse_schema "$ID-new11"
run_import import11-tables "$OLD11" "$ID-new11" "${FAULT[@]}" -e FAULT_QUERY="engine LIKE"
check "a failed table list is retried (exit 1-2, not 0 or 3)" "$([ "$RC" != 0 ] && [ "$RC" != 3 ] && echo retried)" retried
check "a failed table list writes no completion marker" "$(marker "$ID-new11" '*' '*')" 0
run_import import11-parts "$OLD11" "$ID-new11" "${FAULT[@]}" -e FAULT_QUERY="DISTINCT partition_id"
check "a failed partition list is retried" "$([ "$RC" != 0 ] && [ "$RC" != 3 ] && echo retried)" retried
check "a failed partition list does not mark audit done" "$(marker "$ID-new11" audit audit_events)" 0
check "a failed partition list keeps the staged rows" "$(count "$ID-new11" audit.bitnami_import__audit_events)" 5000
run_import import11-clean "$OLD11" "$ID-new11"
check "the clean rerun exits 0" "$RC" 0
check "the clean rerun lands every audit row once" "$(count "$ID-new11" audit.audit_events)" 5100
check "the clean rerun imports the traces" "$(count "$ID-new11" langfuse.traces)" 3000

echo "case: failed_copy_hides_the_password"
# The copy query carries the new server's password; a failed copy must not print it in the Job log.
OLD12=$(copy_volume "$GOLDEN" old12)
start_new "$ID-new12"
new_audit_rows "$ID-new12"
new_langfuse_schema "$ID-new12"
run_import import12 "$OLD12" "$ID-new12" "${FAULT[@]}" -e FAULT_QUERY="INSERT INTO FUNCTION remote"
check "a failed copy is retried (exit 1-2, not 0 or 3)" "$([ "$RC" != 0 ] && [ "$RC" != 3 ] && echo retried)" retried
check_log "the failed copy's error is still logged" "$LOG" "NETWORK_ERROR"
check "the Job log does not carry the password" "$(grep -cF -- "$PW" "$LOG" || true)" 0
check_log "the password is shown as hidden" "$LOG" "[password hidden]"

echo "case: new_server_down_says_what_to_check"
# The chart's server never answers (as with a Pending claim): the error names the claim to check, and nothing is copied.
OLD13=$(copy_volume "$GOLDEN" old13)
run_import import13 "$OLD13" "$ID-no-such-server" -e NEW_SERVER_WAIT_SECONDS=5 -e NEW_CLAIM=data-test-clickhouse-0
check "an unreachable server is retried (exit 1-2, not 0 or 3)" "$([ "$RC" != 0 ] && [ "$RC" != 3 ] && echo retried)" retried
check_log "the error says the chart's ClickHouse is not running" "$LOG" "did not answer in 5s"
check_log "the error names the claim to check" "$LOG" "data-test-clickhouse-0 is Bound"
check_log "the error points at the README" "$LOG" "ClickHouse claim left Pending by 1.0.0"

echo "case: audit_target_created_when_missing"
OLD3=$(copy_volume "$GOLDEN" old3)
start_new "$ID-new3"
new_langfuse_schema "$ID-new3"
run_import import3 "$OLD3" "$ID-new3"
check "import exits 0 without an audit table" "$RC" 0
check "the audit table is created and filled" "$(count "$ID-new3" audit.audit_events 2>/dev/null || echo missing)" 5000
check "the created audit table keeps the 90-day TTL" \
  "$(q "$ID-new3" "SELECT position(create_table_query, 'toIntervalDay(90)') > 0 FROM system.tables
    WHERE database = 'audit' AND name = 'audit_events'")" 1

echo "case: langfuse_schema_missing_refuses"
OLD4=$(copy_volume "$GOLDEN" old4)
start_new "$ID-new4"
new_audit_rows "$ID-new4"
run_import import4 "$OLD4" "$ID-new4"
check "import refuses (3) without the Langfuse schema" "$RC" 3
check_log "the refusal says to restart Langfuse" "$LOG" "restart"
check "audit is imported before the refusal" "$(count "$ID-new4" audit.audit_events)" 5100
check "audit is marked before the refusal" "$(marker "$ID-new4" audit audit_events)" 1
new_langfuse_schema "$ID-new4"
run_import import4-retry "$OLD4" "$ID-new4"
check "the retry exits 0 once Langfuse built its schema" "$RC" 0
check "the retry imports the traces" "$(count "$ID-new4" langfuse.traces)" 3000
check "the retry does not import audit twice" "$(count "$ID-new4" audit.audit_events)" 5100

echo "case: langfuse_disabled_skips"
OLD5=$(copy_volume "$GOLDEN" old5)
start_new "$ID-new5"
new_audit_rows "$ID-new5"
run_import import5 "$OLD5" "$ID-new5" -e LANGFUSE_ENABLED=false
check "import exits 0 with Langfuse off" "$RC" 0
check_log "the skipped database is logged" "$LOG" "skip database langfuse"
check "audit still imported with Langfuse off" "$(count "$ID-new5" audit.audit_events)" 5100
check "no completion marker while a database was skipped" "$(marker "$ID-new5" '*' '*')" 0

echo "case: temp_server_localhost_only"
LISTEN=$(docker run --rm --user 1001:1001 -v "$FILES/temp-server.xml":/opt/clickhouse-import/temp-server.xml:ro \
  -v "$FILES/temp-users.xml":/opt/clickhouse-import/temp-users.xml:ro --entrypoint clickhouse "$NEW_IMAGE" \
  extract-from-config --config-file=/opt/clickhouse-import/temp-server.xml --key=listen_host 2>/dev/null || true)
check "the temporary server listens on localhost only" "$LISTEN" "127.0.0.1"

echo "case: large_table_copies_within_memory"
# A table larger than ClickHouse's default 256 MiB insert block. Both servers cap a query at 512 MiB, and an INSERT that
# gathers its rows into one 256 MiB block needs a second copy while that block grows.
LARGE=$(new_volume large)
start_old "$ID-seed" "$LARGE"
q "$ID-seed" "CREATE DATABASE IF NOT EXISTS audit; CREATE DATABASE IF NOT EXISTS langfuse; $AUDIT_DDL;
  $(audit_rows large 13000 1 'randomPrintableASCII(25000)')"
stop "$ID-seed"
fsgroup_volume "$LARGE"
# The new server gets the chart's per-query limit too (templates/clickhouse/configmap.yaml), since it receives the rows.
cat > "$WORK/low-memory-users.xml" <<'XML'
<clickhouse><profiles><default><max_memory_usage>536870912</max_memory_usage></default></profiles></clickhouse>
XML
chmod 644 "$WORK/low-memory-users.xml"
start_new "$ID-new14" -v "$WORK/low-memory-users.xml":/etc/clickhouse-server/users.d/low-memory.xml:ro
new_langfuse_schema "$ID-new14"
check "the new server runs the chart's 512 MiB query limit" \
  "$(q "$ID-new14" "SELECT value FROM system.settings WHERE name = 'max_memory_usage'")" 536870912
run_import import14 "$LARGE" "$ID-new14"
check "a table larger than one insert block imports (exit 0)" "$RC" 0
check "every row of the large table is imported" "$(count "$ID-new14" audit.audit_events)" 13000

echo "case: empty_old_volume_refuses_with_a_way_out"
# A claim with no ClickHouse data folder is refused on every upgrade, so the refusal names the opt-out.
EMPTY=$(new_volume empty)
run_import import15 "$EMPTY" "$ID-no-such-server" -e NEW_SERVER_WAIT_SECONDS=5
check "an old claim without ClickHouse data is refused (3)" "$RC" 3
check_log "the refusal says nothing was copied" "$LOG" "Nothing was copied"
check_log "the refusal names the opt-out" "$LOG" "set clickhouse.migrateFromBitnami=false and upgrade again"

echo "case: room_refusal"
BIG=$(new_volume big)
seed_old "$BIG" "randomPrintableASCII(25000)"
start_new "$ID-new6" --tmpfs /var/lib/clickhouse:rw,size=64m,uid=1001,gid=1001,mode=0750
new_audit_rows "$ID-new6"
new_langfuse_schema "$ID-new6"
run_import import6 "$BIG" "$ID-new6"
check "import refuses (3) when the new volume is short" "$RC" 3
check_log "the refusal names the shortfall" "$LOG" "short of"
check "nothing is staged on refusal" "$(staging_tables "$ID-new6")" 0
check "nothing is imported on refusal" "$(count "$ID-new6" audit.audit_events)" 100

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures check(s) failed. Import logs: rerun with the cases above; last log $LOG"
  [ -f "$LOG" ] && tail -20 "$LOG"
  exit 1
fi
echo "all ClickHouse import checks passed"
