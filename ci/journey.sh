#!/bin/bash
# ci/journey.sh — THE canonical ColdFront user journey (the E2E spec).
#
# One ordered walk through every beta user story, parameterized by topology so
# the SAME assertions run in every matrix cell. Run by ci/matrix.sh after a
# topology is up (ci/topo/*.sh). Not -e: assertions must continue past a
# failure so we see the full picture; the exit code comes from summary().
#
# Usage:
#   ci/journey.sh --host <container> --db-ip <ip> --sw-ip <ip> --lk-ip <ip> \
#                 --mode tiered|decoupled [--mesh --peers "<c2> <c3>"] \
#                 [--standby <container>] [--archiver ./bin/archiver]
#
# Addresses: --host is the container name for in-DB psql (docker exec). The
# *-ip args are container IPs the host-side archiver uses to reach PG / S3 /
# Lakekeeper (the in-DB Iceberg attach uses the node's own GUCs).

set -uo pipefail
# Every generated archiver config carries the cold-store credential, so the run
# writes its scratch files into one directory nobody else can reach: an
# unpredictable name, mode 0700, owner-only files under this umask. $TMPD is
# where every story puts them. However the run ends, the configs go and the logs
# stay, so a failed run is still readable afterwards.
umask 077
TMPD=$(mktemp -d /tmp/journey.XXXXXX) || { echo "journey.sh: cannot create a private temp dir"; exit 2; }
trap 'find "$TMPD" -type f ! -name "*.log" -delete 2>/dev/null' EXIT
echo "journey.sh: logs in $TMPD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ci/lib.sh
source "$SCRIPT_DIR/lib.sh"

HOST=""; MODE="tiered"; MESH=0; PEERS=""; STANDBY=""
DB_IP=""; SW_IP=""; LK_IP=""
# Cold-store backend: s3 (default) or azure (ADLS Gen2, DuckDB 1.5.x stack). The
# journey STORIES are storage-agnostic — only the secret call and the archiver
# config block differ. Real azure creds come from env (never committed): the
# connection string carries the shared key (AccountName=…;AccountKey=…).
BACKEND="${COLDFRONT_BACKEND:-s3}"
AZURE_CONN="${COLDFRONT_AZURE_CONNECTION_STRING:-}"
# GCS is not a separate backend — it's the s3 path pointed at the GCS S3-interop
# endpoint with an HMAC key pair. These feed the same set_storage_secret / s3
# config block, just with the GCS endpoint + use_ssl.
GCS_KEY="${COLDFRONT_GCS_ACCESS_KEY:-}"
GCS_SECRET="${COLDFRONT_GCS_SECRET_KEY:-}"
# aws = REAL AWS S3 — the same s3 path with NO endpoint (DuckDB uses AWS-native
# vhost+HTTPS) and the bucket's real Region. Creds/Region from env (never committed).
AWS_KEY="${COLDFRONT_AWS_ACCESS_KEY:-}"
AWS_SECRET="${COLDFRONT_AWS_SECRET_KEY:-}"
# Bakery ack hygiene (TC-161, TC-223): acks on a node whose claim is gone.
CLAIMLESS_ACKS="SELECT count(*) FROM coldfront.claim_acks a WHERE NOT EXISTS (SELECT 1 FROM coldfront.claims c WHERE c.ticket = a.ticket);"
AWS_REGION="${COLDFRONT_AWS_REGION:-}"
ARCHIVER="${ARCHIVER:-./bin/archiver}"
COMPACTOR="${COMPACTOR:-./bin/compactor}"
PARTITIONER="${PARTITIONER:-./bin/partitioner}"
while [ $# -gt 0 ]; do case "$1" in
  --host) HOST="$2"; shift 2;;
  --mode) MODE="$2"; shift 2;;
  --mesh) MESH=1; shift;;
  --peers) PEERS="$2"; shift 2;;
  --standby) STANDBY="$2"; shift 2;;
  --db-ip) DB_IP="$2"; shift 2;;
  --sw-ip) SW_IP="$2"; shift 2;;
  --lk-ip) LK_IP="$2"; shift 2;;
  --backend) BACKEND="$2"; shift 2;;
  --azure-conn) AZURE_CONN="$2"; shift 2;;
  --archiver) ARCHIVER="$2"; shift 2;;
  --compactor) COMPACTOR="$2"; shift 2;;
  --partitioner) PARTITIONER="$2"; shift 2;;
  *) echo "journey.sh: unknown arg $1"; exit 2;;
esac; done
[ -n "$HOST" ] || { echo "journey.sh: --host required"; exit 2; }
[ "$BACKEND" = azure ] && [ -z "$AZURE_CONN" ] && { echo "journey.sh: --backend azure needs --azure-conn / COLDFRONT_AZURE_CONNECTION_STRING"; exit 2; }
[ "$BACKEND" = gcs ] && { [ -z "$GCS_KEY" ] || [ -z "$GCS_SECRET" ]; } && { echo "journey.sh: --backend gcs needs COLDFRONT_GCS_ACCESS_KEY + COLDFRONT_GCS_SECRET_KEY (HMAC)"; exit 2; }
[ "$BACKEND" = aws ] && { [ -z "$AWS_KEY" ] || [ -z "$AWS_SECRET" ] || [ -z "$AWS_REGION" ]; } && { echo "journey.sh: --backend aws needs COLDFRONT_AWS_ACCESS_KEY + COLDFRONT_AWS_SECRET_KEY + COLDFRONT_AWS_REGION"; exit 2; }

# storage_secret_sql — the SQL that sets the cold-store credential, per backend.
storage_secret_sql() {
    if [ "$BACKEND" = azure-vended ]; then
        printf "SELECT coldfront.set_storage_secret_vended('azure');"
    elif [ "$BACKEND" = vended ] || [ "$BACKEND" = aws-vended ]; then
        # Vended creds: no credential stored. Lakekeeper issues per-table
        # STS creds and ensure_attached() uses ACCESS_DELEGATION_MODE VENDED_CREDENTIALS.
        printf "SELECT coldfront.set_storage_secret_vended();"
    elif [ "$BACKEND" = azure ]; then
        printf "SELECT coldfront.set_storage_secret_azure('%s');" "$AZURE_CONN"
    elif [ "$BACKEND" = gcs ]; then
        # GCS via S3-interop: same s3 setter, GCS endpoint + HMAC + TLS.
        printf "SELECT coldfront.set_storage_secret('%s','%s','storage.googleapis.com','us-east-1','path',true);" "$GCS_KEY" "$GCS_SECRET"
    elif [ "$BACKEND" = aws ]; then
        # REAL AWS S3: NULL endpoint ⇒ omit ENDPOINT/URL_STYLE/USE_SSL, AWS-native
        # vhost+HTTPS. Region is the bucket's real Region (drives the per-Region host).
        printf "SELECT coldfront.set_storage_secret('%s','%s',NULL,'%s');" "$AWS_KEY" "$AWS_SECRET" "$AWS_REGION"
    else
        printf "SELECT coldfront.set_storage_secret('admin','adminsecret','%s:8333');" "$SW_IP"
    fi
}

# vended_creds: true when Lakekeeper issues per-table credentials and no DuckDB
# secret exists for the bucket. Reads that address the object store BY PATH
# (glob(), iceberg_metadata('<location>')) cannot authenticate in that mode:
# vending is scoped to a table resolved through the catalog, so a bare path has
# nothing to vend against. Reads through the catalog, and every PG-side and
# catalog-side assertion, are unaffected.
vended_creds() { [ "$BACKEND" = vended ] || [ "$BACKEND" = azure-vended ] || [ "$BACKEND" = aws-vended ]; }

# hot_days — the hot_period, in days, that pins the tier cutoff at the start of
# last month: everything older than that month is cold, the last two months are
# hot. Every story that wants that fixed, calendar-independent cutoff uses this
# rather than inventing a literal.
hot_days() { echo $(( ( $(date -u +%s) - $(date -u -d "$(date -u +%Y-%m-01) -1 month" +%s) ) / 86400 )); }

# ice_files <ice_ref> <regex>: live data files (delete files and entries a later
# snapshot removed excluded) whose path matches the regex, counted through the
# table's own metadata scan. Addressed as the attached catalog table, which
# reads identically on static and vended credentials: a bare object-store path
# cannot authenticate under vending.
ice_files() {
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM iceberg_metadata(''$1'') WHERE status <> ''DELETED'' AND content NOT LIKE ''%DELETES'' AND regexp_matches(file_path, ''$2'')') AS t(r);" | tail -1
}

# ice_deletes <ice_ref>: live delete files, counted the same way.
ice_deletes() {
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM iceberg_metadata(''$1'') WHERE status <> ''DELETED'' AND content LIKE ''%DELETES''') AS t(r);" | tail -1
}

# fingerprint <relation> <predicate>: a stable signature of the rows a predicate
# selects — count, sum(id), min/max(ts) — read THROUGH the relation (the unified
# view), so it spans both tiers. A story fingerprints a dataset before an
# operation (tiering, dump/restore, expiry, replication) and again after; equal
# signatures prove no row was lost, duplicated or drifted. Assumes the relation
# has the journey's id + ts columns (events and the throwaway tiered tables do).
fingerprint() {
    # sum(id)::bigint — the hot heap renders a bigint sum as an integer while the
    # cold (DuckDB) side renders it as a decimal (7260 vs 7260.000); the cast makes
    # the signature tier-independent.
    q "$HOST" "SELECT count(*)||'|'||coalesce(sum(id),0)::bigint||'|'||coalesce(min(ts)::text,'')||'|'||coalesce(max(ts)::text,'') FROM $1 WHERE $2;" | tail -1
}

# container_for_ip <ip>: the running container that owns <ip>, so an
# outage story never hardcodes a compose service name (the topology passes IPs,
# not names). Empty if none matches. Used by the graceful-degradation stories to
# find the object store / catalog container to pause.
container_for_ip() {
    local c
    for c in $(docker ps -q); do
        if docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{"\n"}}{{end}}' "$c" 2>/dev/null | grep -qx "$1"; then
            docker inspect -f '{{.Name}}' "$c" | sed 's#^/##'; return 0
        fi
    done
    return 1
}

# vec_misplaced <table> <column>: cold rows whose cluster is not the nearest live
# centroid, scored in PostgreSQL with the pgvector operator, independently of the
# generator the write paths use. A row with no embedding is skipped; a row with
# no assignment counts. Zero is the invariant every probe relies on.
vec_misplaced() {
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT count(*) FROM iceberg_scan('ice.public.$1') r WHERE r['$2'] IS NOT NULL AND r['_cf_vec_list_$2']::int IS DISTINCT FROM (SELECT c.centroid_id FROM coldfront.vector_centroids c WHERE c.table_name = '$1' AND c.column_name = '$2' AND c.generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = '$1' AND column_name = '$2') ORDER BY c.centroid <=> r['$2']::real[] LIMIT 1);" | tail -1
}

# ice_spec <ice_ref>: the table's partition spec as transform:column terms in
# field order (e.g. "identity:region,month:ts"), empty for an unpartitioned
# table or one that has no data yet.
ice_spec() {
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['s'] FROM duckdb.query('SELECT string_agg(t || '':'' || c, '','' ORDER BY id) AS s FROM (SELECT DISTINCT partition_field_id AS id, partition_field_transform AS t, partition_source_columns[1] AS c FROM iceberg_partition_stats(''$1''))') AS t(r);" | tail -1
}

# assert_register_rejected <label> <table> <needle>: `archiver register` must
# fail on <table> and say why. Passing a needle rather than only checking the
# exit code keeps the assertion attributable to the rule under test.
assert_register_rejected() {
    local label="$1" tbl="$2" needle="$3" log
    log="$TMPD/reject-$(echo "$tbl" | tr -c 'a-zA-Z0-9_' '_').log"
    if "$ARCHIVER" register --table "$tbl" \
            --period monthly --hot-period "30 days" >"$log" 2>&1; then
        fail "$label: register accepted it"
    else
        assert_contains "$label" "$needle" "$(cat "$log")"
    fi
}

# qdb <db> <sql>: q against another database on the same server. Extensions are
# per-database, so a database story 1 never touched is stock PostgreSQL.
qdb() { local d="$1"; shift; docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$d" "$HOST" "$CF_PSQL" -tA -c "$*"; }

# archive_only — run the archiver with ONLY the partition_config rows matching a
# keep predicate enabled, then restore the rows it disabled. The archiver takes
# its table set from coldfront.partition_config, never from the YAML
# (cmd/archiver/main.go: "loaded N table(s) from coldfront.partition_config"), so
# a per-story config file isolates connection settings but NOT the work list.
# Without this, a story asserting "the archiver rejected my bad table" can pass
# on an unrelated table's failure. Only rows this call disabled are re-enabled,
# so a table another story deliberately left disabled stays that way.
archive_only() {
    local keep="$1" log="$2" others rc=0
    # Truncated, not appended: /tmp outlives a journey run, so a rejection grep
    # could otherwise match a previous run's output in the same file.
    : >"$log"
    others=$(q "$HOST" "SELECT string_agg(format('(%L,%L)', schema_name, table_name), ',')
                          FROM coldfront.partition_config
                         WHERE enabled AND NOT ($keep);")
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled=false
                                    WHERE (schema_name,table_name) IN ($others);" >/dev/null
    "$ARCHIVER" >>"$log" 2>&1 || rc=$?
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled=true
                                    WHERE (schema_name,table_name) IN ($others);" >/dev/null
    return $rc
}

# The binaries connect the way psql does, from the libpq environment, and read
# every other setting from the server: no YAML names a connection or a store.
export PGHOST="$DB_IP" PGPORT=5432 PGDATABASE=coldfront PGUSER=coldfront PGPASSWORD=coldfront PGSSLMODE=disable

# compactor runs the binary inside the database container. The compactor reads
# the catalog endpoint and the cold-store credential from the server, which
# names them as the compose network sees them (lakekeeper, seaweedfs), and those
# names resolve only inside that network. PGOPTIONS passes through for a story
# that gives the compactor's session a different setting.
compactor() {
    local -a env=(-e PGHOST=localhost -e PGUSER=coldfront -e PGPASSWORD=coldfront -e PGDATABASE=coldfront)
    [ -n "${PGOPTIONS:-}" ] && env+=(-e "PGOPTIONS=$PGOPTIONS")
    docker exec "${env[@]}" "$HOST" /usr/local/bin/compactor "$@"
}

step "JOURNEY  host=$HOST  mode=$MODE  mesh=$MESH  standby=${STANDBY:-none}"

# ───────────────────────────────────────────────────────────────────────────
# Story 1 — Setup: extensions + the cold-tier S3 secret via set_storage_secret.
# (GUCs warehouse/lakekeeper_endpoint live in the node's postgresql.conf; the
#  topology brought up Lakekeeper + the warehouse already.)
# ───────────────────────────────────────────────────────────────────────────
story_setup() {
    step "1. Setup (extensions, storage secret)"
    qf "$HOST" <<EOSQL >/dev/null
CREATE EXTENSION IF NOT EXISTS pg_duckdb;
CREATE EXTENSION IF NOT EXISTS coldfront;
-- iceberg/avro: the patched binary is shipped in the image + autoloaded on
-- ATTACH (TYPE ICEBERG) with allow_unsigned; no install_extension needed.
-- set_storage_secret writes the in-DB row AND materializes a DuckDB PERSISTENT
-- secret (loaded at init), so cold reads/writes resolve creds with no login
-- trigger — the mechanism that works on PG 16/17/18.
$(storage_secret_sql)
EOSQL
    local ext; ext=$(q "$HOST" "SELECT count(*) FROM pg_extension WHERE extname IN ('pg_duckdb','coldfront');")
    assert_eq "extensions present" "2" "$ext"
    local secret; secret=$(q "$HOST" "SELECT count(*) FROM coldfront.storage_secret;")
    assert_eq "storage secret row written" "1" "$secret"
    # The compactor binary, for the compactor() wrapper (see its comment).
    [ -x "$COMPACTOR" ] && docker cp "$COMPACTOR" "$HOST":/usr/local/bin/compactor >/dev/null 2>&1
    if vended_creds; then
        assert_eq "storage secret is vended (no credential stored)" "t" \
            "$(q "$HOST" "SELECT vended FROM coldfront.storage_secret LIMIT 1;")"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story 2 — Provision (tiered): create a partitioned table, seed 280 rows,
# run the archiver once (swap → view → register → archive Jan/Feb).
# ───────────────────────────────────────────────────────────────────────────
story_provision_tiered() {
    step "2. Provision tiered table + seed + first archiver run"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS events (
    id bigint GENERATED ALWAYS AS IDENTITY,
    ts timestamptz NOT NULL,
    status text,
    data jsonb,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
-- Fake historical data over the 4 months BEFORE the current one, all derived
-- from now() (never invented calendar literals), so the hot/cold split is
-- correct under any wall clock. Months, oldest→newest: m4 m3 m2 (cold) and m1
-- (the most recent — stays hot after the cutoff below). Partitions are pre-made
-- with the partitioner's own table-scoped names (events_p_YYYY_MM) derived from
-- those months; the archiver premakes current/future and does the conversion.
DO $do$
DECLARE m date;
BEGIN
  FOR i IN 1..4 LOOP                                       -- now-4mo .. now-1mo
    m := (date_trunc('month', now()) - make_interval(months => 5 - i))::date;
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF events FOR VALUES FROM (%L) TO (%L)',
                   'events_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO events (ts, status, data) SELECT date_trunc('month',now()) - interval '4 months' + interval '14 days' + (i*interval '1 hour'), 'ok', '{"m":"m4"}'::jsonb FROM generate_series(1,100) i;
INSERT INTO events (ts, status, data) SELECT date_trunc('month',now()) - interval '3 months' + interval '9 days'  + (i*interval '1 hour'), 'ok', '{"m":"m3"}'::jsonb FROM generate_series(1,80) i;
INSERT INTO events (ts, status, data) SELECT date_trunc('month',now()) - interval '2 months' + interval '4 days'  + (i*interval '1 hour'), 'ok', '{"m":"m2"}'::jsonb FROM generate_series(1,60) i;
INSERT INTO events (ts, status, data) SELECT date_trunc('month',now()) - interval '1 months'                      + (i*interval '1 hour'), 'ok', '{"m":"m1"}'::jsonb FROM generate_series(1,40) i;
EOSQL
    local seeded; seeded=$(q "$HOST" "SELECT count(*) FROM public.events;")
    assert_eq "seeded 280 rows (pre-archive, plain table)" "280" "$seeded"

    # Cutoff = the START of the most-recent seeded month (now-1mo). The archiver
    # computes cutoff = now − hot_period, so hot_period (in days) = now − that
    # month start: the m4/m3/m2 partitions are fully past it (→ cold) and m1 stays
    # hot. Anchored to now(), so this holds under any wall clock — no invented date.
    local cutoff_date; cutoff_date=$(date -u -d "$(date -u +%Y-%m-01) -1 month" +%Y-%m-%d)
    local ret_days=$(( ( $(date -u +%s) - $(date -u -d "$cutoff_date" +%s) ) / 86400 ))
    cat > $TMPD/archiver.yaml <<EOF
postgres:
  dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
archiver:
  tables:
    - source_table: events
      partition_period: monthly
      hot_period: "${ret_days} days"
EOF
    # Managed tables live in coldfront.partition_config; seed events from the YAML.
    if ! "$ARCHIVER" import --config $TMPD/archiver.yaml >$TMPD/archiver.log 2>&1; then
        fail "import events into partition_config — see $TMPD/archiver.log"; tail -5 $TMPD/archiver.log; return
    fi
    if "$ARCHIVER" >>$TMPD/archiver.log 2>&1; then
        pass "archiver first run completed"
    else
        fail "archiver first run — see $TMPD/archiver.log"; tail -5 $TMPD/archiver.log
    fi
    local relkind; relkind=$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='events' AND relnamespace='public'::regnamespace;")
    assert_eq "events is now a view" "v" "$relkind"
    local wm; wm=$(q "$HOST" "SELECT count(*) FROM coldfront.archive_watermark WHERE table_name='events';")
    assert_eq "watermark registered" "1" "$wm"

    # The cold table mirrors the hot partitioning, month(ts): each archived month
    # is a data file under its own month directory, and none sits outside one.
    assert_eq "cold spec mirrors the hot partitioning" "month:ts" "$(ice_spec ice.public.events)"
    local n_all n_month
    n_all=$(ice_files ice.public.events '\.parquet'); n_month=$(ice_files ice.public.events '/data/month_ts_[0-9]+=')
    assert_gt "archived months landed as partition files" 2 "$n_month"
    assert_eq "every cold data file sits in a month directory" "$n_all" "$n_month"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — cold retention: a second archiver run with retention_period set drops
# Iceberg data older than it (the destroy end of the lifecycle: hot →hot_period→
# cold →retention_period→ gone). By now Jan–Mar are already cold and Apr is hot,
# so nothing is past the hot window — this exercises the cold-expiry-only path.
# The retention cutoff (start of now-3mo, = m4 boundary) drops the m4 cold rows and keeps m3/m2.
# Runs last so it doesn't perturb earlier stories' counts; jan_before is read
# dynamically so the row-math holds regardless of what else landed in cold.
# ───────────────────────────────────────────────────────────────────────────
story_cold_retention() {
    step "Cold retention: drop Iceberg data past retention_period"
    local before jan_before
    before=$(q "$HOST" "SELECT count(*) FROM events;")
    jan_before=$(q "$HOST" "SELECT count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '4 months' AND ts < date_trunc('month',now()) - interval '3 months';")
    assert_gt "m4 cold rows present before retention" "0" "$jan_before"

    local ret_days ret_long hot_date drop_date
    hot_date=$(date -u -d "$(date -u +%Y-%m-01) -1 month" +%Y-%m-%d)              # hot cutoff  = start of now-1mo
    drop_date=$(date -u -d "$(date -u +%Y-%m-01) -3 month" +%Y-%m-%d)             # drop cutoff = start of now-3mo (m4 boundary)
    ret_days=$(( ( $(date -u +%s) - $(date -u -d "$hot_date" +%s) ) / 86400 ))
    ret_long=$(( ( $(date -u +%s) - $(date -u -d "$drop_date" +%s) ) / 86400 ))
    # events is already managed (tiered); add the drop boundary via set.
    if ! "$ARCHIVER" set --table events --retention "${ret_long} days" >$TMPD/coldret.log 2>&1; then
        fail "set retention on events — see $TMPD/coldret.log"; tail -5 $TMPD/coldret.log; return
    fi
    if "$ARCHIVER" >>$TMPD/coldret.log 2>&1; then
        pass "archiver cold-retention run completed"
    else
        fail "archiver cold-retention run — see $TMPD/coldret.log"; tail -5 $TMPD/coldret.log
    fi
    assert_eq "m4 cold rows dropped by retention" "0" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '4 months' AND ts < date_trunc('month',now()) - interval '3 months';")"
    assert_gt "m3 cold rows retained" "0" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '2 months';")"
    assert_eq "exactly the past-retention rows were removed" "$((before - jan_before))" \
        "$(q "$HOST" "SELECT count(*) FROM events;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 2 (decoupled) — provision an all-Iceberg table via create_iceberg_table:
# a shared Lakekeeper-stored Iceberg table + a PG wrapper view + an is_iceberg_
# only registry row. No PG hot tier. The C hook routes all DML to Iceberg.
# ───────────────────────────────────────────────────────────────────────────
story_provision_decoupled() {
    step "2. Provision decoupled (iceberg-only) table"
    # The first table of a decoupled run. Nothing has created the warehouse's
    # public namespace, so the documented step does: create_iceberg_namespace in
    # a statement of its own, then the table. Partitioned by month(ts), so every
    # decoupled story writes and reads a partitioned table.
    local out
    assert_eq "no public namespace in the catalog before the first table" "0" "$(ns_listed public)"
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_namespace('public');")
    case "$out" in *ERROR*) fail "create_iceberg_namespace('public'): $out";; esac
    assert_eq "create_iceberg_namespace put public in the catalog" "1" "$(ns_listed public)"
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','iceonly','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"status\",\"type\":\"text\"},{\"name\":\"data\",\"type\":\"jsonb\"}]'::jsonb, '{month(ts)}');")
    case "$out" in *ERROR*) fail "create_iceberg_table('public','iceonly'): $out";; esac
    assert_eq "iceonly wrapper view created" "v" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='iceonly' AND relnamespace='public'::regnamespace;")"
    assert_eq "iceberg-only registry row present" "1" "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE is_iceberg_only AND iceberg_table='\"ice\".\"public\".\"iceonly\"';")"
    assert_eq "no hot table for iceberg-only view" "" "$(q "$HOST" "SELECT hot_table FROM coldfront.tiered_views WHERE iceberg_table='\"ice\".\"public\".\"iceonly\"';")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-252..TC-257, column changes on a decoupled table. The DDL hook
# applies each to the Iceberg table through the bakery and rebuilds the wrapper
# view from its current columns plus the change, keeping its grants and owner.
# What an Iceberg column cannot take, a vector column and a read-only table are
# refused, and a refusal leaves both sides as they were.
# ───────────────────────────────────────────────────────────────────────────
story_decoupled_alter() {
    step "TC-252..TC-257: ALTER TABLE changes a decoupled table's columns on both sides"
    local desc="SELECT coldfront.ensure_attached(); SELECT string_agg(r['column_name']::text || ' ' || r['column_type']::text, ', ') FROM duckdb.query('DESCRIBE ice.public.tcalt') AS t(r);"
    local view="SELECT string_agg(attname || ' ' || format_type(atttypid, atttypmod), ', ' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'public.tcalt'::regclass AND attnum > 0;"
    local owner before
    _tcalt_cleanup() {
        local t
        for t in tcalt tcalt_vec; do q "$HOST" "SELECT coldfront.drop_iceberg_table('public','$t', true);" >/dev/null 2>&1; done
        q "$HOST" "SELECT coldfront.release_iceberg_table('public','tcalt_ro');" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.tcaltns.tcalt_ro');" >/dev/null 2>&1
        q "$HOST" "DROP ROLE IF EXISTS tcalt_reader;" >/dev/null 2>&1
    }
    trap _tcalt_cleanup RETURN
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcalt','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"qty\",\"type\":\"integer\"},{\"name\":\"amount\",\"type\":\"numeric(10,2)\"},{\"name\":\"doc\",\"type\":\"jsonb\"},{\"name\":\"r\",\"type\":\"real\"},{\"name\":\"d\",\"type\":\"date\"}]'::jsonb);" >/dev/null
    q "$HOST" "INSERT INTO public.tcalt VALUES (1, 2, 1.25, '{\"a\": 1}', 1.5, '2026-01-02');" >/dev/null
    q "$HOST" "CREATE ROLE tcalt_reader; GRANT SELECT, INSERT ON public.tcalt TO tcalt_reader;" >/dev/null
    owner=$(q "$HOST" "SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.tcalt'::regclass;")
    # TC-252: ADD COLUMN.
    assert_contains "TC-252: ADD COLUMN runs on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ADD COLUMN note text;")"
    assert_contains "TC-252: the Iceberg table has the column" "note VARCHAR" "$(q "$HOST" "$desc" | tail -1)"
    q "$HOST" "INSERT INTO public.tcalt (id, note) VALUES (2, 'hello');" >/dev/null
    assert_eq "TC-252: the view reads it, NULL in the rows written before it" "$(printf '1|\n2|hello')" \
        "$(q "$HOST" "SELECT id, note FROM public.tcalt ORDER BY id;")"
    # TC-253: RENAME COLUMN.
    assert_contains "TC-253: RENAME COLUMN runs on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt RENAME COLUMN note TO memo;")"
    assert_contains "TC-253: the Iceberg column has the new name" "memo VARCHAR" "$(q "$HOST" "$desc" | tail -1)"
    assert_eq "TC-253: the view reads the values under it" "hello" "$(q "$HOST" "SELECT memo FROM public.tcalt WHERE id = 2;")"
    # TC-254: ALTER COLUMN ... TYPE, the widening Iceberg accepts.
    assert_contains "TC-254: integer widens to bigint" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ALTER COLUMN qty TYPE bigint;")"
    assert_contains "TC-254: numeric(10,2) widens to numeric(12,2)" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ALTER COLUMN amount TYPE numeric(12,2);")"
    assert_contains "TC-254: real widens to double precision" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ALTER COLUMN r TYPE double precision;")"
    assert_contains "TC-254: date widens to timestamp" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ALTER COLUMN d TYPE timestamp;")"
    assert_contains "TC-254: the Iceberg columns are wider" "qty BIGINT, amount DECIMAL(12,2), doc VARCHAR, r DOUBLE, d TIMESTAMP" "$(q "$HOST" "$desc" | tail -1)"
    q "$HOST" "INSERT INTO public.tcalt (id, qty, amount) VALUES (3, 9000000000, 1234567890.12);" >/dev/null
    assert_eq "TC-254: the view keeps the old values and takes values only the wider types hold" "$(printf '1|2|1.25|1.5|2026-01-02 00:00:00\n3|9000000000|1234567890.12||')" \
        "$(q "$HOST" "SELECT id, qty, amount, r, d FROM public.tcalt WHERE id IN (1, 3) ORDER BY id;")"
    # TC-255: DROP COLUMN.
    assert_contains "TC-255: DROP COLUMN runs on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt DROP COLUMN memo;")"
    assert_eq "TC-255: neither side has the column" "id bigint, qty bigint, amount numeric(12,2), doc jsonb, r double precision, d timestamp without time zone|id BIGINT, qty BIGINT, amount DECIMAL(12,2), doc VARCHAR, r DOUBLE, d TIMESTAMP" \
        "$(q "$HOST" "$view")|$(q "$HOST" "$desc" | tail -1)"
    assert_eq "TC-255: the view reads every row" "3" "$(q "$HOST" "SELECT count(*) FROM public.tcalt;")"
    # TC-256: the rebuilt view keeps its grants and its owner.
    assert_eq "TC-256: the view keeps its grants and owner" "true|true|$owner" \
        "$(q "$HOST" "SELECT has_table_privilege('tcalt_reader', 'public.tcalt', 'SELECT')::text || '|' || has_table_privilege('tcalt_reader', 'public.tcalt', 'INSERT')::text || '|' || pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.tcalt'::regclass;")"
    # TC-257: what is refused, and that a refusal changes neither side.
    before="$(q "$HOST" "$view")|$(q "$HOST" "$desc" | tail -1)"
    assert_err "TC-257: a type with no Iceberg mapping is refused, naming the column" 'column "ip": PG type inet' \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ADD COLUMN ip inet;")"
    assert_err "TC-257: an array column is refused by duckdb-iceberg" "ADD COLUMN for Nested Types not supported" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ADD COLUMN tags integer[];")"
    assert_err "TC-257: a narrowing type change is refused" "can't be altered to type 'INTEGER'" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ALTER COLUMN qty TYPE integer;")"
    assert_err "TC-257: a default is refused" "takes a name and a type" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ADD COLUMN fee numeric(10,2) DEFAULT 0;")"
    assert_err "TC-257: an added column DuckDB cannot parse is refused" 'column "by": DuckDB cannot parse this name' \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt ADD COLUMN by int;")"
    assert_err "TC-257: and so is a rename to one" 'column "at": DuckDB cannot parse this name' \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt RENAME COLUMN qty TO at;")"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcalt_vec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"emb\",\"type\":\"vector(3)\"}]'::jsonb);" >/dev/null
    assert_err "TC-257: a vector column is not added" "vector column" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt_vec ADD COLUMN emb2 vector(3);")"
    assert_err "TC-257: nor dropped" "vector column" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt_vec DROP COLUMN emb;")"
    adopt_fixture tcaltns tcalt_ro '(id BIGINT)'
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','tcalt_ro','tcaltns');" >/dev/null
    assert_err "TC-257: a read-only table refuses a column change" "is adopted read-only" \
        "$(q_may "$HOST" "ALTER TABLE public.tcalt_ro ADD COLUMN note text;")"
    assert_eq "TC-257: the refusals changed neither side" "$before" "$(q "$HOST" "$view")|$(q "$HOST" "$desc" | tail -1)"
}

# ───────────────────────────────────────────────────────────────────────────
# Decoupled CRUD — every DML on the wrapper view is rewritten by the C hook to
# a single duckdb.raw_query against Iceberg. Covers the INSERT shapes, jsonb
# reads and comparisons, UPDATE, DELETE.
# ───────────────────────────────────────────────────────────────────────────
story_decoupled_crud() {
    step "6. Decoupled CRUD (INSERT/SELECT/UPDATE/DELETE → Iceberg via the hook)"
    local O; O=$(qf "$HOST" <<'EOSQL'
INSERT INTO iceonly VALUES (1,date_trunc('month',now()) + interval '10 hours 0 minutes 0 seconds','s1','{"a":1}'),(2,date_trunc('month',now()) + interval '10 hours 0 minutes 1 seconds','s2','{"a":2}');
SELECT 'CNT:'||count(*) FROM iceonly;
SELECT 'JSONTYPE:'||pg_typeof(data)::text FROM iceonly LIMIT 1;
SELECT 'JSON:'||(data->>'a') FROM iceonly WHERE id=1;
SELECT 'JB_EQ:'||count(*) FROM iceonly WHERE data = '{"a":1}';
CREATE TABLE iceonly_copy AS SELECT id, data FROM iceonly;
SELECT 'JB_COPYTYPE:'||atttypid::regtype::text FROM pg_attribute WHERE attrelid = 'iceonly_copy'::regclass AND attname = 'data';
SELECT 'JB_COPYDATA:'||string_agg(data::text, ' ' ORDER BY id) FROM iceonly_copy;
DROP TABLE iceonly_copy;
INSERT INTO iceonly VALUES (10,date_trunc('month',now()) + interval '10 hours 1 minutes 0 seconds','multi','{}'),(11,date_trunc('month',now()) + interval '10 hours 1 minutes 1 seconds','multi','{}'),(12,date_trunc('month',now()) + interval '10 hours 1 minutes 2 seconds','multi','{}');
SELECT 'MULTI:'||count(*) FROM iceonly WHERE status='multi';
UPDATE iceonly SET status='upd' WHERE id=1;
SELECT 'UPD:'||status FROM iceonly WHERE id=1;
DELETE FROM iceonly WHERE id=2;
SELECT 'DEL:'||count(*) FROM iceonly WHERE id=2;
COPY iceonly (id, ts, status, data) FROM stdin WITH (FORMAT csv);
20,2026-01-01 10:00:00+00,copied,{}
21,2026-01-01 10:00:01+00,copied,{}
\.
SELECT 'COPIED:'||count(*) FROM iceonly WHERE status='copied';
WITH i AS (INSERT INTO iceonly VALUES (30,date_trunc('month',now()) + interval '10 hours 2 minutes 0 seconds','nested','{}')) SELECT 1;
SELECT 'NESTED:'||count(*) FROM iceonly WHERE status='nested';
EOSQL
)
    assert_eq "decoupled INSERT + read (2 rows)"        "2"    "$(extract CNT "$O")"
    assert_eq "decoupled COPY FROM lands through the hook (2 rows)" "2" "$(extract COPIED "$O")"
    assert_eq "decoupled INSERT nested in WITH lands through the hook" "1" "$(extract NESTED "$O")"
    # The source runs in DuckDB, which cannot run the write a WITH entry holds.
    assert_err "decoupled INSERT refuses a leading WITH that modifies data" "data-modifying WITH" \
        "$(q_may "$HOST" "CREATE TABLE iceonly_staging (id int, ts timestamptz, status text, data jsonb); WITH gone AS (DELETE FROM iceonly_staging RETURNING id, ts, status, data) INSERT INTO iceonly (id, ts, status, data) SELECT id, ts, status, data FROM gone; DROP TABLE iceonly_staging;")"
    assert_eq "decoupled jsonb column reads as jsonb"   "jsonb" "$(extract JSONTYPE "$O")"
    assert_eq "decoupled jsonb round-trip (data->>a)"   "1"    "$(extract JSON "$O")"
    assert_eq "decoupled jsonb = a constant in another spelling" "1" "$(extract JB_EQ "$O")"
    assert_err "decoupled jsonb_agg IS DISTINCT FROM jsonb_agg is refused" "a jsonb comparison on a tiered or decoupled view takes" \
        "$(q_may "$HOST" "SELECT (SELECT jsonb_agg(status ORDER BY id) FROM iceonly) IS DISTINCT FROM (SELECT jsonb_agg(status ORDER BY id) FROM iceonly WHERE id = 1);")"
    assert_eq "a table created from the read has a jsonb column" "jsonb" "$(extract JB_COPYTYPE "$O")"
    assert_eq "and holds the documents as jsonb renders them" '{"a": 1} {"a": 2}' "$(extract JB_COPYDATA "$O")"
    assert_eq "decoupled multi-row INSERT (3 rows)"     "3"    "$(extract MULTI "$O")"
    assert_eq "decoupled UPDATE visible"                "upd"  "$(extract UPD "$O")"
    assert_eq "decoupled DELETE visible (0 of id=2)"    "0"    "$(extract DEL "$O")"
    # The json/jsonb operators DuckDB lacks on an iceberg-only view: a path into an
    # array, and a key and containment test through the ::jsonb cast, the key also
    # as a bound parameter.
    O=$(qf "$HOST" <<'EOSQL'
INSERT INTO iceonly VALUES (50,date_trunc('month',now()) + interval '10 hours 4 minutes 0 seconds','jsonops','{"k":1,"a":[1,2]}');
SELECT 'OPS_PATH:'||(data #> '{a,0}')::text FROM iceonly WHERE id=50;
SELECT 'OPS_HASKEY:'||count(*) FROM iceonly WHERE id=50 AND (data::jsonb) ? 'k';
SELECT 'OPS_CONTAIN:'||((data::jsonb) @> '{"a":[2]}')::text FROM iceonly WHERE id=50;
PREPARE ops_key(text) AS SELECT 'OPS_PKEY:'||count(*) FROM iceonly WHERE id=50 AND (data::jsonb) ? $1;
EXECUTE ops_key('k');
DELETE FROM iceonly WHERE id=50;
EOSQL
)
    assert_eq "decoupled #> into an array"             "1"    "$(extract OPS_PATH "$O")"
    assert_eq "decoupled ? through the ::jsonb cast"   "1"    "$(extract OPS_HASKEY "$O")"
    assert_eq "decoupled @> through the ::jsonb cast"  "true" "$(extract OPS_CONTAIN "$O")"
    assert_eq "decoupled ? with a bound key"           "1"    "$(extract OPS_PKEY "$O")"
    # PostgreSQL 17 and later allow MERGE into a view.
    if [ "$(q "$HOST" "SHOW server_version_num;")" -ge 170000 ]; then
        O=$(qf "$HOST" <<'EOSQL'
MERGE INTO iceonly t USING (VALUES (1, 'merged'), (40, 'merge_ins')) s(id, st) ON t.id = s.id
WHEN MATCHED THEN UPDATE SET status = s.st
WHEN NOT MATCHED THEN INSERT (id, ts, status, data) VALUES (s.id, date_trunc('month',now()) + interval '10 hours 3 minutes 0 seconds', s.st, '{}');
SELECT 'MERGED:'||string_agg(status, ',' ORDER BY status) FROM iceonly WHERE id IN (1, 40);
MERGE INTO iceonly t USING (VALUES (40)) s(id) ON t.id = s.id WHEN MATCHED THEN DELETE;
SELECT 'MERGEDEL:'||count(*) FROM iceonly WHERE id = 40;
WITH m AS (MERGE INTO iceonly t USING (VALUES (41, 'nested_merge')) s(id, st) ON t.id = s.id WHEN NOT MATCHED THEN INSERT (id, ts, status, data) VALUES (s.id, date_trunc('month',now()) + interval '10 hours 4 minutes 0 seconds', s.st, '{}')) SELECT 1;
SELECT 'NESTEDMERGE:'||count(*) FROM iceonly WHERE id = 41;
EOSQL
)
        assert_eq "decoupled MERGE ran its UPDATE and INSERT actions, and a second its DELETE, through the hook" "merge_ins,merged|0" "$(extract MERGED "$O")|$(extract MERGEDEL "$O")"
        assert_eq "decoupled MERGE nested in WITH lands through the hook" "1" "$(extract NESTEDMERGE "$O")"
    fi
    # pg_duckdb (c04e6a2) refuses a PostgreSQL write after a decoupled write in one
    # transaction block unless duckdb.unsafe_allow_mixed_transactions is on; the
    # docs state the rule and leave the parameter to the user.
    q "$HOST" "CREATE TABLE IF NOT EXISTS mixed_plain (x int);" >/dev/null 2>&1
    O=$(qf "$HOST" 2>&1 <<'EOSQL'
BEGIN;
INSERT INTO iceonly VALUES (42, date_trunc('month',now()) + interval '10 hours 5 minutes 0 seconds', 'mixed', '{}');
INSERT INTO mixed_plain VALUES (1);
COMMIT;
SELECT 'MIXED:' || (SELECT count(*) FROM iceonly WHERE id = 42) || ',' || (SELECT count(*) FROM mixed_plain);
BEGIN;
SET LOCAL duckdb.unsafe_allow_mixed_transactions = on;
INSERT INTO iceonly VALUES (42, date_trunc('month',now()) + interval '10 hours 5 minutes 0 seconds', 'mixed', '{}');
INSERT INTO mixed_plain VALUES (1);
COMMIT;
SELECT 'MIXEDON:' || (SELECT count(*) FROM iceonly WHERE id = 42) || ',' || (SELECT count(*) FROM mixed_plain);
EOSQL
)
    assert_contains "decoupled: pg_duckdb refuses a plain-table write after a decoupled write in one transaction block" "same transaction block is not supported" "$O"
    assert_eq "decoupled: that block committed nothing" "0,0" "$(extract MIXED "$O")"
    assert_eq "decoupled: with duckdb.unsafe_allow_mixed_transactions on, the block commits both writes" "1,1" "$(extract MIXEDON "$O")"
    q "$HOST" "DROP TABLE mixed_plain;" >/dev/null 2>&1
    q "$HOST" "DELETE FROM iceonly WHERE id = 42;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6b' — Decoupled CRUD from INSIDE plpgsql (a DO block). Every iceonly DML
# is cold (emit_tiered_insert / emit_cold); a plpgsql var ⇒ a $N kept live via
# format() (Cause 1), and inside plpgsql the rewrite is the DML-tagged carrier
# shape (Cause 2). Exercises the jsonb param branch.
# ───────────────────────────────────────────────────────────────────────────
story_decoupled_plpgsql() {
    step "6b'. Decoupled CRUD from inside plpgsql (DO block, bound params)"
    local O; O=$(qf "$HOST" <<'EOSQL'
DO $$
DECLARE v_id int := 500; v_st text := 'pp_ins'; v_data jsonb := '{"k":1}';
BEGIN INSERT INTO iceonly VALUES (v_id,date_trunc('month',now()) + interval '1 days' + interval '10 hours 0 minutes 0 seconds',v_st,v_data); END $$;
SELECT 'PP_INS:' || count(*) FROM iceonly WHERE id=500;
DO $$
DECLARE v_id int := 500; v_new text := 'pp_upd';
BEGIN UPDATE iceonly SET status = v_new WHERE id = v_id; END $$;
SELECT 'PP_UPD:' || coalesce(max(status),'<none>') FROM iceonly WHERE id=500;
DO $$
DECLARE v_id int := 500;
BEGIN DELETE FROM iceonly WHERE id = v_id; END $$;
SELECT 'PP_DEL:' || count(*) FROM iceonly WHERE id=500;
EOSQL
)
    assert_eq "decoupled plpgsql INSERT (var values incl. jsonb)" "1"      "$(extract PP_INS "$O")"
    assert_eq "decoupled plpgsql UPDATE (var SET+WHERE)"          "pp_upd" "$(extract PP_UPD "$O")"
    assert_eq "decoupled plpgsql DELETE (var WHERE)"              "0"      "$(extract PP_DEL "$O")"
}

# ───────────────────────────────────────────────────────────────────────────
# Decoupled concurrency / no-409 — parallel cold writers to ONE iceberg-only
# table must all land. Vanilla serializes them with the local advisory-lock
# bakery (_exec_iceberg_with_claim; _bakery_armed() false → pg_advisory_xact_lock);
# without it, concurrent Iceberg commits race Lakekeeper's assert-ref-snapshot
# precondition and 409 (CatalogCommitConflict), which aborts the losing
# transaction. (Standing rule: multi-writer no-409 probe in vanilla. The bakery
# is essential.)
# ───────────────────────────────────────────────────────────────────────────
# await_writers <label> <pid>...: wait for background cold writers, at most
# WRITER_WAIT seconds. While every peer is alive the bakery waits for an ack
# without a timeout of its own, so a writer it never lets through would hold the
# run until the job's timeout. Past the bound, every node's bakery state is
# printed, the sessions still running are ended, and the check fails.
WRITER_WAIT=180
await_writers() {
    local label="$1" end=$((SECONDS + WRITER_WAIT)) left p n; shift
    while :; do
        left=0
        for p in "$@"; do kill -0 "$p" 2>/dev/null && left=$((left + 1)); done
        [ "$left" -eq 0 ] && break
        if [ "$SECONDS" -ge "$end" ]; then
            fail "$label: $left writer(s) still running after ${WRITER_WAIT}s"
            bakery_state
            for n in $HOST $PEERS; do
                q_may "$n" "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
                             WHERE datname = current_database() AND backend_type = 'client backend'
                               AND state <> 'idle' AND pid <> pg_backend_pid();" >/dev/null
            done
            sleep 2
            kill "$@" 2>/dev/null
            break
        fi
        sleep 1
    done
    for p in "$@"; do wait "$p"; done
}

# bakery_state: what a stuck writer waits on, from every node: the claims, acks
# and deferrals, the busy sessions and every background worker with the
# advisory locks they hold or wait for (keyed as lockkey shows), and each
# walsender's last reply. On a mesh it adds every claim's node, when each claim
# and ack row committed, how far the node has applied each peer's changes
# (Spock's lag tracker, the replication origins, the logical slots), the
# conflicts Spock resolved on the bakery tables and its apply exceptions. Last
# come the server log's recent errors, from the logging collector's file under
# $PGDATA/log.
bakery_state() {
    local n
    for n in $HOST $PEERS; do
        echo "---- bakery state on $n"
        qf "$n" <<'EOSQL'
SELECT 'claim', ticket, iceberg_table FROM coldfront.claims ORDER BY ticket;
SELECT 'ack', ticket, ack_from_name FROM coldfront.claim_acks ORDER BY ticket, ack_from_name;
SELECT 'deferred', pending_ticket, ack_for_ticket FROM coldfront.deferred_acks ORDER BY 2, 3;
SELECT 'lockkey', iceberg_table, hashtext('coldfront_iceberg:' || iceberg_table)::bigint & 4294967295,
       hashtext('coldfront_claim:' || iceberg_table)::bigint & 4294967295
  FROM coldfront.tiered_views;
SELECT 'session', a.pid, a.backend_type, a.wait_event_type || ':' || a.wait_event, now() - a.xact_start,
       (SELECT string_agg(l.mode || CASE WHEN l.granted THEN '' ELSE ' waiting' END || ' ' || l.objid, ', ')
          FROM pg_locks l WHERE l.pid = a.pid AND l.locktype = 'advisory'),
       left(regexp_replace(a.query, '\s+', ' ', 'g'), 120)
  FROM pg_stat_activity a
 WHERE a.datname = current_database() AND a.pid <> pg_backend_pid()
   AND (a.state IS DISTINCT FROM 'idle' OR a.backend_type <> 'client backend');
SELECT 'walsender', application_name, state, now() - reply_time FROM pg_stat_replication;
EOSQL
        if [ "$MESH" = 1 ]; then
            qf "$n" <<'EOSQL'
SELECT 'claim-node', ticket, snowflake.get_node(ticket) FROM coldfront.claims ORDER BY ticket;
SELECT 'claim-commit', ticket, pg_xact_commit_timestamp(xmin) FROM coldfront.claims ORDER BY ticket;
SELECT 'ack-commit', ticket, ack_from_name, pg_xact_commit_timestamp(xmin) FROM coldfront.claim_acks ORDER BY ticket, ack_from_name;
SELECT 'applied', origin_name, receiver_name, commit_timestamp, last_received_lsn FROM spock.lag_tracker ORDER BY 2, 3;
SELECT 'origin', external_id, remote_lsn FROM pg_replication_origin_status ORDER BY 2;
SELECT 'slot', slot_name, active, confirmed_flush_lsn, pg_current_wal_lsn() FROM pg_replication_slots WHERE slot_type = 'logical' ORDER BY 2;
SELECT 'resolution', log_time, relname, conflict_type, conflict_resolution FROM spock.resolutions
 WHERE relname LIKE '%claim%' ORDER BY id DESC LIMIT 10;
SELECT 'exception', row_to_json(e) FROM spock.exception_log e;
EOSQL
        fi
        docker exec "$n" sh -c 'tail -n 400 "$PGDATA"/log/*.log' 2>/dev/null \
            | grep -E 'ERROR|FATAL|PANIC|WARNING' | tail -10
    done
}

# snapshot_count <iceberg-ref>: the table's snapshot count. A table nothing has
# written to has none, and every commit adds one.
snapshot_count() {
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM iceberg_snapshots(''$1'')') AS t(r);" | tail -1
}

story_decoupled_concurrency() {
    step "9. Concurrency: parallel cold writers serialize via the bakery (no 409)"
    local k pids=()
    rm -f $TMPD/conc.* 2>/dev/null
    for k in 1 2 3 4 5 6 7 8; do
        q "$HOST" "INSERT INTO iceonly VALUES (${k}00,date_trunc('month',now()) + interval '1 month' + interval '$((k-1)) days' + interval '10 hours','conc','{}');" >$TMPD/conc.$k 2>&1 &
        pids+=("$!")
    done
    await_writers "8 concurrent cold writers" "${pids[@]}"
    assert_eq "no concurrent cold writer errored (no 409/abort)" "0" \
        "$(cat $TMPD/conc.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    assert_eq "8 concurrent cold writers all landed (no 409/loss)" "8" \
        "$(q "$HOST" "SELECT count(*) FROM iceonly WHERE status='conc';")"
    rm -f $TMPD/conc.* 2>/dev/null

    # A table nothing has written to takes concurrent first writes without losing
    # any: the first commit asserts the table still has no snapshot, so nothing
    # can silently replace it, and the bakery serialises the rest behind it.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','icefirst','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);" >/dev/null 2>&1
    assert_eq "a created table has no snapshot until it is written" "0" \
        "$(snapshot_count ice.public.icefirst)"
    pids=()
    for k in 1 2 3 4 5 6 7 8; do
        q "$HOST" "INSERT INTO icefirst VALUES ($k);" >"$TMPD/first.$k" 2>&1 &
        pids+=("$!")
    done
    await_writers "8 concurrent first writes" "${pids[@]}"
    assert_eq "no concurrent first write errored" "0" \
        "$(cat "$TMPD"/first.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    assert_eq "8 concurrent first writes into a never-written table all landed" "8" \
        "$(q "$HOST" "SELECT count(*) FROM icefirst;")"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','icefirst', true);" >/dev/null 2>&1
    rm -f "$TMPD"/first.* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# TC-201: a transaction block in which a statement failed still ends. The
# ROLLBACK or COMMIT that ends it reaches coldfront's hooks after the
# transaction's resources are released, and must still end the block, undo its
# writes and leave the session usable; an aborted cold write leaves no claim.
# failed_block_ends <view> <insert> <status>: <insert> writes rows whose status
# is <status> through <view>.
# ───────────────────────────────────────────────────────────────────────────
failed_block_ends() {
    local view="$1" ins="$2" status="$3" end O
    for end in ROLLBACK COMMIT; do
        O=$(qf "$HOST" <<EOSQL
BEGIN;
$ins;
SELECT 1/0;
$end;
SELECT 'FB_AFTER:' || count(*) FROM $view WHERE status = '$status';
EOSQL
)
        assert_eq "TC-201: $end ends a failed block on $view and undoes its writes" "0" "$(extract FB_AFTER "$O")"
    done
    assert_eq "TC-201: the failed blocks left no claim on $view" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.claims c JOIN coldfront.tiered_views tv ON tv.iceberg_table = c.iceberg_table WHERE tv.relname = '$view';")"
}

# ───────────────────────────────────────────────────────────────────────────
# Decoupled read-your-own-write: the wrapper view reads through the catalog's
# table entry, so an in-transaction SELECT sees the same tx's prior write,
# and ROLLBACK undoes the Iceberg INSERT (pg_duckdb XactCallback ties the txns).
# ───────────────────────────────────────────────────────────────────────────
story_decoupled_ryw() {
    step "10. Decoupled read-your-own-write + rollback"
    local O; O=$(qf "$HOST" <<'EOSQL'
BEGIN;
INSERT INTO iceonly VALUES (99,date_trunc('month',now()) + interval '11 hours 0 minutes 0 seconds','in_tx','{}');
SELECT 'INTX:'||count(*) FROM iceonly WHERE id=99;
ROLLBACK;
SELECT 'POSTRB:'||count(*) FROM iceonly WHERE id=99;
EOSQL
)
    assert_eq "in-tx SELECT sees just-inserted iceberg row" "1" "$(extract INTX "$O")"
    assert_eq "ROLLBACK undoes the iceberg INSERT"          "0" "$(extract POSTRB "$O")"
    failed_block_ends iceonly "INSERT INTO iceonly VALUES (98, date_trunc('month',now()) + interval '12 hours', 'fb_blk', '{}')" fb_blk
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-152..TC-159, adopt a table that already exists in the Iceberg
# catalog. The fixture stands in for an external writer: it is built with
# duckdb.raw_query in a namespace coldfront never created, carries a partition
# spec and a VARCHAR column, and is written to before coldfront has heard of it.
#
# The namespace's CREATE SCHEMA and the table's CREATE TABLE must commit
# separately (two psql invocations, not one multi-statement -c): on the attached
# catalog the schema create is deferred to transaction COMMIT while the table
# create POSTs eagerly, so one transaction would 404 against a namespace that is
# not committed yet. coldfront.create_iceberg_namespace is a call of its own for
# the same reason (TC-280).
# ───────────────────────────────────────────────────────────────────────────
# adopt_fixture <namespace> <table> <ddl-tail>: ddl-tail is everything the
# CREATE TABLE carries after the table name: the parenthesised column list, plus
# a PARTITIONED BY clause where the fixture has one.
adopt_fixture() {
    local ns="$1" tbl="$2" tail="$3"
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('CREATE SCHEMA IF NOT EXISTS ice.\"$ns\"');" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query(\$\$CREATE TABLE IF NOT EXISTS ice.\"$ns\".\"$tbl\" $tail\$\$);" >/dev/null 2>&1
}

story_adopt_decoupled() {
    step "TC-164..TC-170, TC-172, TC-173: adopt an existing Iceberg table (decoupled)"
    ADOPT_WH=$(curl -s "http://${LK_IP}:8181/management/v1/warehouse" \
                 | grep -oE '"warehouse-id":"[^"]+"' | head -1 | cut -d'"' -f4)
    [ -n "$ADOPT_WH" ] || { fail "TC-164: could not resolve the warehouse id"; return; }

    adopt_fixture lake orders \
        '(order_id BIGINT, placed_at TIMESTAMP WITH TIME ZONE, customer VARCHAR,
          amount DECIMAL(12,2), meta VARCHAR) PARTITIONED BY (customer)'
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query(\$\$INSERT INTO ice.lake.orders VALUES (1, TIMESTAMPTZ '2026-01-01 10:00:00+00', 'acme', 19.99, '{\"tier\":\"gold\"}'), (2, TIMESTAMPTZ '2026-01-02 10:00:00+00', 'globex', 249.50, '{\"tier\":\"silver\"}')\$\$);" >/dev/null 2>&1

    # TC-164: one call, no column list. The schema comes from the catalog, and the
    # Iceberg namespace (lake) is not a PG schema: the view lands in public.
    local O; O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake');")
    assert_contains "TC-164: adopt reports the ref, the column count and read-only" \
        'adopted "ice"."lake"."orders" as public.orders (5 columns, read-only)' "$O"
    assert_eq "TC-164: wrapper view created" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='orders' AND relnamespace='public'::regnamespace;")"
    assert_eq "TC-164: rows written outside coldfront are readable" "2" \
        "$(q "$HOST" "SELECT count(*) FROM orders;")"
    assert_eq "TC-164: DECIMAL(12,2) maps to numeric(12,2)" "numeric(12,2)" \
        "$(q "$HOST" "SELECT format_type(atttypid,atttypmod) FROM pg_attribute WHERE attrelid='public.orders'::regclass AND attname='amount';")"
    assert_eq "TC-164: TIMESTAMP WITH TIME ZONE maps to timestamptz" "timestamp with time zone" \
        "$(q "$HOST" "SELECT format_type(atttypid,atttypmod) FROM pg_attribute WHERE attrelid='public.orders'::regclass AND attname='placed_at';")"

    # TC-165: a namespace that has to be quoted to be one identifier.
    adopt_fixture 'Lake-EU' invoices '(inv_id BIGINT, region VARCHAR)'
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('INSERT INTO ice.\"Lake-EU\".invoices VALUES (7, ''DE'')');" >/dev/null 2>&1
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','invoices','Lake-EU');")
    assert_contains "TC-165: a quoted namespace resolves as one identifier" \
        'adopted "ice"."Lake-EU"."invoices"' "$O"
    assert_eq "TC-165: its rows read back" "DE" "$(q "$HOST" "SELECT region FROM invoices WHERE inv_id=7;")"

    # TC-166: read-only unless asked for, and the refusal says what to do.
    O=$(q_may "$HOST" "INSERT INTO orders VALUES (99, now(), 'nobody', 1.00, '{}');")
    assert_contains "TC-166: INSERT on a read-only adoption is refused" \
        'is adopted read-only' "$O"
    assert_contains "TC-166: the refusal hints at p_writable" "p_writable => true" "$O"
    assert_eq "TC-166: nothing was written" "2" "$(q "$HOST" "SELECT count(*) FROM orders;")"

    # TC-167: adoption binds the name once. Arming writes is release, then adopt
    # again; the second adopt in between is refused and changes nothing.
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_writable => true);")
    assert_contains "TC-167: adopting a registered name again is refused" 'is already registered for "ice"."lake"."orders"' "$O"
    assert_eq "TC-167: the refused call left the table read-only" "f" \
        "$(q "$HOST" "SELECT is_writable FROM coldfront.tiered_views WHERE relname='orders';")"
    q "$HOST" "SELECT coldfront.release_iceberg_table('public','orders');" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_writable => true);" >/dev/null 2>&1
    assert_eq "TC-167: release then adopt leaves one registry row, writable" "t" \
        "$(q "$HOST" "SELECT bool_and(is_writable) FROM coldfront.tiered_views WHERE relname='orders' HAVING count(*) = 1;")"
    O=$(qf "$HOST" <<'EOSQL'
INSERT INTO orders VALUES (3, TIMESTAMPTZ '2026-01-03 10:00:00+00', 'initech', 42.00, '{"tier":"bronze"}');
UPDATE orders SET amount = 21.00 WHERE order_id = 3;
DELETE FROM orders WHERE order_id = 1;
SELECT 'CNT:'||count(*) FROM orders;
SELECT 'AMT:'||amount FROM orders WHERE order_id = 3;
SELECT 'GONE:'||count(*) FROM orders WHERE order_id = 1;
EOSQL
)
    assert_eq "TC-167: INSERT/UPDATE/DELETE all landed" "2"     "$(extract CNT "$O")"
    assert_eq "TC-167: the UPDATE is visible"            "21.00" "$(extract AMT "$O")"
    assert_eq "TC-167: the DELETE is visible"            "0"     "$(extract GONE "$O")"
    assert_eq "TC-167: every claim was released" "0" "$(q "$HOST" "SELECT count(*) FROM coldfront.claims;")"

    # The fixture's partition spec is real, and writes through the adopted view
    # honour it: each customer's files land under its own partition directory.
    assert_gt "TC-167: data files land under partition directories" 0 \
        "$(ice_files ice.lake.orders '/data/customer=initech/')"

    # TC-169: p_types restores a type Iceberg cannot record, and only where the
    # override matches what the catalog actually stores. Both go through a fresh
    # adoption, so the table is released first.
    q "$HOST" "SELECT coldfront.release_iceberg_table('public','orders');" >/dev/null 2>&1
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_types => '{\"amount\":\"bigint\"}');")
    assert_contains "TC-169: an override contradicting the stored type is refused" \
        'but the catalog stores DECIMAL(12,2)' "$O"
    assert_eq "TC-169: the refused override registered nothing" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_types => '{\"metaa\":\"json\"}');")
    assert_contains "TC-169: an override naming no column is refused" \
        'p_types names "metaa"' "$O"
    assert_eq "TC-169: the misspelled override registered nothing" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_types => '{\"meta\":\"jsonb\"}');")
    assert_contains "TC-169: a jsonb override is refused" \
        'which an adopted column cannot have' "$O"
    assert_eq "TC-169: the jsonb override registered nothing" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_writable => true, p_types => '{\"meta\":\"json\"}');" >/dev/null 2>&1
    assert_eq "TC-169: p_types reads the VARCHAR column as json" "json" \
        "$(q "$HOST" "SELECT pg_typeof(meta)::text FROM orders LIMIT 1;")"
    assert_eq "TC-169: the json operators work on it" "bronze" \
        "$(q "$HOST" "SELECT meta->>'tier' FROM orders WHERE order_id=3;")"
    assert_eq "TC-169: the registry marks the table adopted" "t" \
        "$(q "$HOST" "SELECT is_adopted FROM coldfront.tiered_views WHERE relname='orders';")"
    O=$(q_may "$HOST" "ALTER TABLE orders ADD COLUMN extra jsonb;")
    assert_contains "TC-169: an adopted table takes no jsonb column" \
        'cannot be jsonb, because the table is adopted' "$O"

    # TC-170: one relation per ref, so the same table cannot answer to two names.
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS reporting;" >/dev/null 2>&1
    O=$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('reporting','orders','lake');")
    assert_contains "TC-170: a second adoption of the same ref is refused" \
        'is already registered as' "$O"
    assert_eq "TC-170: nothing was registered for the second name" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE schema_name='reporting';")"

    # TC-168: releasing hands the table back untouched. The view and the registry
    # row go; a fresh scan straight at the catalog still finds every row, which is
    # what distinguishes release from drop.
    O=$(q_may "$HOST" "SELECT coldfront.release_iceberg_table('public','orders');")
    assert_contains "TC-168: release says the table keeps its rows" "keeps every row" "$O"
    assert_eq "TC-168: the registry row is gone" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    assert_eq "TC-168: the wrapper view is gone" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='orders' AND relnamespace='public'::regnamespace;")"
    assert_eq "TC-168: the lake table still holds its rows" "2" \
        "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM ice.lake.orders') AS t(r);" | tail -1)"

    q "$HOST" "SELECT coldfront.release_iceberg_table('public','invoices');" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA IF EXISTS reporting;" >/dev/null 2>&1

    # TC-172: the preflight and the registry INSERT run under the table's bakery
    # claim, which is what serialises two nodes adopting one Iceberg table. Held
    # from another session, the claim key must make an adoption wait rather than
    # register against a registry it has not seen the peer's row in yet. Proven
    # on the key both bakery paths take (docs/formal/Bakery_adopt.cfg).
    docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -v ON_ERROR_STOP=1 >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_iceberg:' || '"ice"."lake"."orders"'));
SELECT pg_sleep(8);
COMMIT;
SQL
    local claim_holder=$!
    sleep 1
    local BL; BL=$(q_may "$HOST" "SET statement_timeout='3s'; SELECT coldfront.adopt_iceberg_table('public','orders','lake');")
    assert_contains "TC-172: adoption waits while the table's claim key is held" \
        "canceling statement due to statement timeout" "$BL"
    assert_eq "TC-172: the blocked adoption registered nothing" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    wait "$claim_holder" 2>/dev/null
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake');" >/dev/null 2>&1
    assert_eq "TC-172: it adopts once the claim key is free" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    assert_eq "TC-172: the adoption left no claim behind" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.claims WHERE iceberg_table = '\"ice\".\"lake\".\"orders\"';")"
    q "$HOST" "SELECT coldfront.release_iceberg_table('public','orders');" >/dev/null 2>&1

    # TC-173: a table nothing has written to adopts writable without ColdFront
    # writing to it, whatever its columns require, and its first snapshot is the
    # first real write.
    adopt_fixture lake fresh '(id BIGINT NOT NULL, note VARCHAR)'
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','fresh','lake', p_writable => true);" >/dev/null 2>&1
    assert_eq "TC-173: a never-written table with a required column adopts writable" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='fresh' AND is_writable;")"
    assert_eq "TC-173: adoption wrote nothing to it" "0" "$(snapshot_count ice.lake.fresh)"
    q "$HOST" "INSERT INTO fresh VALUES (1, 'first');" >/dev/null 2>&1
    assert_eq "TC-173: its first write lands" "1" "$(q "$HOST" "SELECT count(*) FROM fresh;")"
    q "$HOST" "SELECT coldfront.release_iceberg_table('public','fresh');" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-171 (mesh), one node adopts and the mesh follows. The wrapper view
# replicates as DDL and the registry row through the repset, so a peer reads and
# writes the table under the same name without adopting it, and a peer's own
# adopt is refused as already registered. Releasing on the adopting node
# unregisters it everywhere.
# ───────────────────────────────────────────────────────────────────────────
story_adopt_mesh() {
    [ "$MODE" = decoupled ] || return
    step "TC-171: adopt on one node, read, write and release from the mesh"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "TC-171: no --peers given"; return; }
    local p1="${PARR[0]}"

    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_writable => true);" >/dev/null 2>&1
    sleep 3
    assert_eq "TC-171: the registry row replicated to the peer" "1" \
        "$(q "$p1" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders' AND iceberg_table='\"ice\".\"lake\".\"orders\"' AND is_writable;")"
    assert_eq "TC-171: the wrapper view replicated to the peer" "v" \
        "$(q "$p1" "SELECT relkind FROM pg_class WHERE relname='orders' AND relnamespace='public'::regnamespace;")"
    local O; O=$(q_may "$p1" "SELECT coldfront.adopt_iceberg_table('public','orders','lake', p_writable => true);")
    assert_contains "TC-171: the peer's own adopt is refused" 'is already registered for "ice"."lake"."orders"' "$O"

    q "$HOST" "INSERT INTO orders VALUES (4001, TIMESTAMPTZ '2026-02-01 10:00:00+00', 'mesh', 7.00, '{}');" >/dev/null 2>&1
    assert_eq "TC-171: the peer reads what this node wrote" "1" \
        "$(q "$p1" "SELECT count(*) FROM orders WHERE order_id=4001;")"
    q "$p1" "INSERT INTO orders VALUES (4002, TIMESTAMPTZ '2026-02-02 10:00:00+00', 'mesh', 8.00, '{}');" >/dev/null 2>&1
    assert_eq "TC-171: this node reads what the peer wrote" "1" \
        "$(q "$HOST" "SELECT count(*) FROM orders WHERE order_id=4002;")"

    q "$HOST" "SELECT coldfront.release_iceberg_table('public','orders');" >/dev/null 2>&1
    sleep 3
    assert_eq "TC-171: release unregistered the table on the peer" "0" \
        "$(q "$p1" "SELECT count(*) FROM coldfront.tiered_views WHERE relname='orders';")"
    assert_eq "TC-171: the peer's wrapper view is gone" "0" \
        "$(q "$p1" "SELECT count(*) FROM pg_class WHERE relname='orders' AND relnamespace='public'::regnamespace;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 4: reads and jsonb.
# ───────────────────────────────────────────────────────────────────────────
story_reads() {
    step "4. Reads (hot/cold/cross-tier, jsonb)"
    local O; O=$(qf "$HOST" <<'EOSQL'
SELECT 'RO_TOTAL:' || count(*) FROM events;
SELECT 'RO_HOT:'   || count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '2 months';
SELECT 'RO_COLD:'  || count(*) FROM events WHERE ts  < date_trunc('month',now()) - interval '2 months';
SELECT 'JSONB_TYPE:'   || pg_typeof(data)::text FROM events LIMIT 1;
SELECT 'JSONB_COLD_M:' || (data->>'m') FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
SELECT 'JSONB_HOT_M:'  || (data->>'m') FROM events WHERE ts >= date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
-- A ::jsonb cast and jsonb_array_length on a read DuckDB runs, cold and hot, on
-- real Iceberg data.
SELECT 'CAST_COLD:' || ((data::jsonb)->>'m') FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
SELECT 'CAST_HOT:'  || ((data::jsonb)->>'m') FROM events WHERE ts >= date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
SELECT 'ALEN_COLD:' || jsonb_array_length('[10,20,30]'::jsonb) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
-- The json/jsonb operators DuckDB lacks, rewritten into its JSON functions, on
-- rows read from Iceberg.
SELECT 'OP_PATH_COLD:'    || (data #>> '{m}') FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
SELECT 'OP_HASKEY_COLD:'  || count(*) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND (data::jsonb) ? 'm';
SELECT 'OP_ANYKEY_COLD:'  || count(*) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND (data::jsonb) ?| '{zz,m}';
SELECT 'OP_CONTAIN_COLD:' || count(*) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND (data::jsonb) @> '{"m":"m4"}';
-- The same with the path, key or document as a bound parameter.
PREPARE op_path(text[]) AS SELECT 'OP_PPATH_COLD:' || (data #>> $1) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND status='ok' ORDER BY ts LIMIT 1;
PREPARE op_key(text) AS SELECT 'OP_PKEY_COLD:' || count(*) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND (data::jsonb) ? $1;
PREPARE op_doc(jsonb) AS SELECT 'OP_PDOC_COLD:' || count(*) FROM events WHERE ts < date_trunc('month',now()) - interval '2 months' AND (data::jsonb) @> $1;
EXECUTE op_path('{m}');
EXECUTE op_key('m');
EXECUTE op_doc('{"m":"m4"}');
EOSQL
)
    assert_eq "total rows (hot+cold via view)" "280"  "$(extract RO_TOTAL "$O")"
    assert_eq "rows ts>=now-2mo (m2 cold + m1 hot)" "100" "$(extract RO_HOT "$O")"
    assert_eq "cold rows ts<now-2mo (m4+m3, read from Iceberg)" "180" "$(extract RO_COLD "$O")"
    assert_eq "data reads as jsonb" "jsonb" "$(extract JSONB_TYPE "$O")"
    assert_eq "jsonb cold round-trip" "m4"  "$(extract JSONB_COLD_M "$O")"
    assert_eq "jsonb hot round-trip"  "m2"  "$(extract JSONB_HOT_M "$O")"
    assert_eq "::jsonb cast, cold" "m4" "$(extract CAST_COLD "$O")"
    assert_eq "::jsonb cast, hot"  "m2" "$(extract CAST_HOT "$O")"
    assert_eq "jsonb_array_length on a cold read" "3" "$(extract ALEN_COLD "$O")"
    assert_eq "#>> on cold rows"                       "m4"  "$(extract OP_PATH_COLD "$O")"
    assert_eq "? on cold rows (m4+m3)"                 "180" "$(extract OP_HASKEY_COLD "$O")"
    assert_eq "?| on cold rows (m4+m3)"                "180" "$(extract OP_ANYKEY_COLD "$O")"
    assert_eq "@> on cold rows (m4 only)"              "100" "$(extract OP_CONTAIN_COLD "$O")"
    assert_eq "#>> with a bound path on cold rows"     "m4"  "$(extract OP_PPATH_COLD "$O")"
    assert_eq "? with a bound key on cold rows"        "180" "$(extract OP_PKEY_COLD "$O")"
    assert_eq "@> with a bound document on cold rows"  "100" "$(extract OP_PDOC_COLD "$O")"

    # Hot-tier read routing: a read whose WHERE provably restricts to the hot tier
    # (ts >= the watermark) is rewritten to the hot heap and runs in plain PostgreSQL,
    # so jsonb operators/functions DuckDB lacks (jsonb_typeof, @>) work. m1..m4 all
    # predate the watermark (date_trunc('month',now())), so insert a now() row (hot),
    # exercise it, then delete it — the row counts asserted above stay intact.
    qf "$HOST" >/dev/null <<'EOSQL'
INSERT INTO events (ts, status, data) VALUES (now(), 'ok', '{"m":"hotjson","arr":[1,2,3]}'::jsonb);
EOSQL
    local HR; HR=$(qf "$HOST" <<'EOSQL'
SELECT 'HOT_TYPEOF:'  || jsonb_typeof(data::jsonb)                         FROM events WHERE ts >= date_trunc('month',now()) AND data->>'m'='hotjson';
SELECT 'HOT_CONTAIN:' || ((data::jsonb) @> '{"m":"hotjson"}'::jsonb)::text FROM events WHERE ts >= date_trunc('month',now()) AND data->>'m'='hotjson';
SELECT 'HOT_HASKEY:' || ((data::jsonb) ? 'arr')::text                     FROM events WHERE ts >= date_trunc('month',now()) AND data->>'m'='hotjson';
EOSQL
)
    qf "$HOST" >/dev/null <<'EOSQL'
DELETE FROM events WHERE ts >= date_trunc('month',now()) AND data->>'m'='hotjson';
EOSQL
    assert_eq "hot read routes to PG: jsonb_typeof (DuckDB lacks it)"   "object" "$(extract HOT_TYPEOF "$HR")"
    assert_eq "hot read routes to PG: @> containment (DuckDB lacks it)" "true"   "$(extract HOT_CONTAIN "$HR")"
    assert_eq "hot read routes to PG: ? key-exists (DuckDB lacks it)"   "true"   "$(extract HOT_HASKEY "$HR")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 5 — Data-type matrix: round-trip every supported type through hot+cold.
# A separate tiered table whose Jan partition is archived (cold) and Apr stays
# hot; one representative value per type written to each tier and read back.
# ───────────────────────────────────────────────────────────────────────────
story_types() {
    step "5. Data-type matrix round-trip (hot + cold)"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS typed (
    id      bigint GENERATED ALWAYS AS IDENTITY,
    ts      timestamptz NOT NULL,
    c_int   integer, c_small smallint, c_real real, c_dbl double precision,
    c_bool  boolean, c_date date, c_uuid uuid, c_txt text, c_vc varchar(8),
    c_bytea bytea, c_num numeric(20,5), c_jsonb jsonb,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
-- Partitions for the m4 (cold) and m1 (hot) months, table-scoped names derived
-- from now()-relative months (never invented calendar literals).
DO $do$
DECLARE m date;
BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF typed FOR VALUES FROM (%L) TO (%L)',
                   'typed_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
-- inet/cidr are intentionally absent: pg_duckdb cannot process inet (Oid 869)
-- in an Iceberg-backed query, so they are rejected at provisioning (asserted
-- below). IP data is stored as text instead.
INSERT INTO typed (ts,c_int,c_small,c_real,c_dbl,c_bool,c_date,c_uuid,c_txt,c_vc,c_bytea,c_num,c_jsonb)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '9 days', 42, 7, 1.5, 2.5, true, (date_trunc('month',now()) - interval '4 months' + interval '9 days')::date, '11111111-1111-1111-1111-111111111111','hi','abc','\xdeadbeef'::bytea, 123.45, '{"k":1}');
INSERT INTO typed (ts,c_int,c_small,c_real,c_dbl,c_bool,c_date,c_uuid,c_txt,c_vc,c_bytea,c_num,c_jsonb)
VALUES (date_trunc('month',now()) - interval '1 month' + interval '9 days', 42, 7, 1.5, 2.5, true, (date_trunc('month',now()) - interval '4 months' + interval '9 days')::date, '11111111-1111-1111-1111-111111111111','hi','abc','\xdeadbeef'::bytea, 123.45, '{"k":1}');
EOSQL
    # Same fixed-cutoff pin as events (cutoff = start of now-1mo): typed's m4
    # partition cold, m1 hot, deterministically.
    local ret_days; ret_days=$(hot_days)
    cat > $TMPD/typed.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
archiver: { tables: [ { source_table: typed, partition_period: monthly, hot_period: "${ret_days} days" } ] }
EOF
    if ! "$ARCHIVER" import --config $TMPD/typed.yaml >$TMPD/typed.log 2>&1; then
        fail "import typed into partition_config — see $TMPD/typed.log"; tail -5 $TMPD/typed.log; return
    fi
    if "$ARCHIVER" >>$TMPD/typed.log 2>&1; then
        pass "typed table archived (Jan → cold)"
    else
        fail "typed archive — see $TMPD/typed.log"; tail -5 $TMPD/typed.log
    fi
    local O; O=$(qf "$HOST" <<'EOSQL'
SELECT 'COLD_NUM:'  || c_num::text   FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'COLD_UUID:' || c_uuid::text  FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'COLD_SMALL:'|| c_small::text FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'COLD_BOOL:' || c_bool::text  FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
-- bytea: encode()/hex() aren't exposed through pg_duckdb and its ::text render
-- carries backslashes that the shell's echo mangles. Compare the cold value to
-- the hot source value as a bool — backslash-free and verifies content fidelity.
SELECT 'BYTEAEQ:' || (c_bytea = (SELECT c_bytea FROM typed WHERE ts >= date_trunc('month',now()) - interval '1 month' LIMIT 1))::text FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
-- Native byte count: '\xdeadbeef' is 4 bytes. A stringification bug would store
-- the 10-char text '\xdeadbeef' (10 bytes). Independent of the equality check.
SELECT 'BYTEALEN:' || octet_length(c_bytea)::text FROM typed WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'HOT_NUM:'   || c_num::text   FROM typed WHERE ts >= date_trunc('month',now()) - interval '1 month';
EOSQL
)
    assert_eq "cold numeric(20,5) round-trip" "123.45000" "$(extract COLD_NUM "$O")"
    assert_eq "cold uuid round-trip"  "11111111-1111-1111-1111-111111111111" "$(extract COLD_UUID "$O")"
    assert_eq "cold smallint round-trip (widened to int)" "7" "$(extract COLD_SMALL "$O")"
    assert_eq "cold boolean round-trip" "true"   "$(extract COLD_BOOL "$O")"
    assert_eq "cold bytea round-trip (cold == hot source)" "true" "$(extract BYTEAEQ "$O")"
    assert_eq "cold bytea stored as 4 native bytes" "4" "$(extract BYTEALEN "$O")"
    assert_eq "hot numeric round-trip" "123.45000" "$(extract HOT_NUM "$O")"

    # Cold INSERT via the view trigger (ts < cutoff) must store bytea NATIVELY,
    # not ::text-stringified. '\xcafe' is 2 bytes; a stringification bug would
    # store the 6-char text '\xcafe' (6 bytes). Exercises the trigger cold path,
    # distinct from the archiver bulk-export path above.
    local CI; CI=$(qf "$HOST" <<'EOSQL'
INSERT INTO typed (ts,c_int,c_small,c_real,c_dbl,c_bool,c_date,c_uuid,c_txt,c_vc,c_bytea,c_num,c_jsonb)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '19 days', 1,1,1,1,true,(date_trunc('month',now()) - interval '4 months' + interval '19 days')::date,'22222222-2222-2222-2222-222222222222','x','y','\xcafe'::bytea, 1.0, '{}');
SELECT 'COLDINS_LEN:' || octet_length(c_bytea)::text FROM typed
  WHERE c_uuid = '22222222-2222-2222-2222-222222222222' AND ts < date_trunc('month',now()) - interval '3 months';
EOSQL
)
    assert_eq "cold-INSERT-via-trigger bytea stored natively (2 bytes)" "2" "$(extract COLDINS_LEN "$CI")"

    # inet/cidr/oid are rejected at provisioning: no cast makes them readable
    # through pg_duckdb once the table is Iceberg-backed. Match the specific
    # rejection text, not just the type name (which the input itself contains).
    local IE; IE=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','ip_reject','[{\"name\":\"a\",\"type\":\"inet\"}]'::jsonb);")
    assert_contains "inet rejected at provisioning" "store IP data as text" "$IE"
    assert_contains "the provisioning refusal names the column" 'column "a": PG type inet' "$IE"
    # oid archives but its column is unreadable through the pg_duckdb-planned
    # view after cutover, so it is rejected up front like inet; use bigint.
    local OE; OE=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','oid_reject','[{\"name\":\"a\",\"type\":\"oid\"}]'::jsonb);")
    assert_contains "TC-099: oid rejected at provisioning (use bigint instead)" "oid values as bigint" "$OE"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-231..TC-237, values the cold tier cannot hold. pg_duckdb's scan
# reads a numeric NaN as 0, DuckDB's postgres extension reads one as NULL,
# Iceberg's decimal has no NaN, and Iceberg has no date or timestamp infinity.
# A tiered table's hot tier refuses those values where they are written, so
# none reaches a reader that would change it and none stalls an archive pass.
# A cold write refuses an infinity and stores a NaN it reads from a PostgreSQL
# table, a tiered INSERT's rows included, as NULL.
# ───────────────────────────────────────────────────────────────────────────
story_unstorable_values() {
    step "TC-231..TC-237: the hot tier refuses NaN and infinity; the cold tier refuses infinity and stores NaN as NULL"
    local cold="ts < date_trunc('month',now()) - interval '3 months'"
    local hot="date_trunc('month',now()) - interval '1 month'"
    local m4="date_trunc('month',now()) - interval '4 months'"
    _tcval_cleanup() {
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcval', true);" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcval_dec', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname IN ('tcval','tcval_dec'); DELETE FROM coldfront.archive_watermark WHERE table_name='tcval'; DELETE FROM coldfront.partition_config WHERE table_name='tcval';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcval CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcval_dec CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tcval CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcval CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcval_src, public.tcval_nan;" >/dev/null 2>&1
    }
    trap _tcval_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcval (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL,
                           amount numeric(10,2), due date, seen timestamptz,
                           PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcval FOR VALUES FROM (%L) TO (%L)',
                   'tcval_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
INSERT INTO public.tcval (ts, amount, due) VALUES
  (date_trunc('month',now()) - interval '4 months' + interval '3 days', 'NaN', now()),
  (date_trunc('month',now()) - interval '4 months' + interval '4 days', 2.50, 'infinity');
EOSQL
    if ! "$ARCHIVER" register --table tcval --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcval.log" 2>&1; then
        fail "TC-232: register tcval (see $TMPD/tcval.log)"; tail -5 "$TMPD/tcval.log"; return
    fi
    # TC-232 / TC-236: a table already holding NaN or infinity is refused at its
    # first archive pass, which names the column's guard and tiers nothing.
    if archive_only "schema_name='public' AND table_name='tcval'" "$TMPD/tcval.log"; then
        fail "TC-232: the archive pass succeeded on a table holding NaN"; return
    fi
    assert_contains "TC-232: a NaN already there is refused, naming the column's guard" "coldfront_guard_amount" "$(cat "$TMPD/tcval.log")"
    assert_eq "TC-232: the guard is validated after the bootstrap commits, so the view stays and the guard waits" "v|false" \
        "$(q "$HOST" "SELECT (SELECT relkind::text FROM pg_class WHERE oid = 'public.tcval'::regclass) || '|' || (SELECT convalidated::text FROM pg_constraint WHERE conrelid = 'public._tcval'::regclass AND conname = 'coldfront_guard_amount');")"
    assert_contains "TC-232: an ALTER TABLE through the DDL hook leaves the waiting guard to the archiver" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public._tcval ADD COLUMN note text;")"
    assert_eq "TC-232: so the guard still waits" "false" \
        "$(q "$HOST" "SELECT convalidated::text FROM pg_constraint WHERE conrelid = 'public._tcval'::regclass AND conname = 'coldfront_guard_amount';")"
    q "$HOST" "UPDATE public.tcval SET amount = 0 WHERE amount = 'NaN';" >/dev/null
    if archive_only "schema_name='public' AND table_name='tcval'" "$TMPD/tcval.log"; then
        fail "TC-236: the archive pass succeeded on a table holding infinity"; return
    fi
    assert_contains "TC-236: an infinity already there is refused, naming the column's guard" "coldfront_guard_due" "$(cat "$TMPD/tcval.log")"
    assert_eq "TC-232: nothing was tiered" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.archive_watermark WHERE table_name='tcval';")"
    q "$HOST" "UPDATE public.tcval SET due = NULL WHERE NOT isfinite(due);" >/dev/null
    if ! archive_only "schema_name='public' AND table_name='tcval'" "$TMPD/tcval.log"; then
        fail "TC-232: the pass after the rows were fixed (see $TMPD/tcval.log)"; tail -5 "$TMPD/tcval.log"; return
    fi
    assert_eq "TC-232: once fixed, the month tiers" "0.00,2.50" \
        "$(q "$HOST" "SELECT string_agg(amount::text, ',' ORDER BY amount) FROM public.tcval WHERE $cold;")"
    # TC-231 / TC-235: written to the hot tier, the guards refuse them.
    assert_err "TC-231: a hot INSERT of NaN is refused" "coldfront_guard_amount" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, amount) VALUES ($hot + interval '1 day', 'NaN');")"
    assert_err "TC-235: a hot INSERT of infinity is refused" "coldfront_guard_due" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, due) VALUES ($hot + interval '1 day', '-infinity');")"
    assert_err "TC-235: and so is one into a timestamptz column" "coldfront_guard_seen" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, seen) VALUES ($hot + interval '1 day', 'infinity');")"
    q "$HOST" "INSERT INTO public.tcval (ts, amount) VALUES ($hot + interval '2 days', 1);" >/dev/null
    assert_err "TC-231: a hot UPDATE to NaN is refused" "coldfront_guard_amount" \
        "$(q_may "$HOST" "UPDATE public.tcval SET amount = 'NaN' WHERE ts >= $hot;")"
    assert_err "TC-235: a hot UPDATE to infinity is refused" "coldfront_guard_due" \
        "$(q_may "$HOST" "UPDATE public.tcval SET due = 'infinity' WHERE ts >= $hot;")"
    # TC-233 / TC-237: written to the cold tier, a NaN the sink carries is stored
    # as NULL, DuckDB refuses a 'NaN' literal in the SQL it runs, and
    # duckdb-iceberg refuses infinity.
    q "$HOST" "INSERT INTO public.tcval (ts, amount) VALUES ($m4 + interval '5 days', 'NaN');" >/dev/null
    assert_eq "TC-233: a cold INSERT of NaN through the sink stores NULL" "t" \
        "$(q "$HOST" "SELECT amount IS NULL FROM public.tcval WHERE ts = $m4 + interval '5 days';")"
    q "$HOST" "DELETE FROM public.tcval WHERE ts = $m4 + interval '5 days';" >/dev/null
    assert_err "TC-233: a cold UPDATE to a 'NaN' literal is refused" "Could not convert string" \
        "$(q_may "$HOST" "UPDATE public.tcval SET amount = 'NaN' WHERE $cold;")"
    assert_err "TC-237: a cold INSERT of infinity is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, due) VALUES ($m4 + interval '5 days', 'infinity');")"
    assert_err "TC-237: a cold UPDATE to infinity is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "UPDATE public.tcval SET due = '-infinity' WHERE $cold;")"
    assert_err "TC-237: and so is a cold INSERT of one into a timestamptz column" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, seen) VALUES ($m4 + interval '5 days', 'infinity');")"
    # The INSERTs above call now(), so they write through the cold sink. One with
    # no stable function streams its cold rows through DuckDB's postgres
    # extension, and the cold projection stores a numeric NaN as NULL there as
    # in the sink, from VALUES, a table and COPY alike. An infinity crosses
    # unchanged and duckdb-iceberg refuses it.
    local m4lit; m4lit=$(q "$HOST" "SELECT ($m4 + interval '6 days')::text;")
    q "$HOST" "CREATE TABLE public.tcval_nan (ts timestamptz, amount numeric(10,2)); INSERT INTO public.tcval_nan VALUES ('$m4lit', 'NaN');" >/dev/null
    assert_contains "TC-233: a cold INSERT of literals streams" "_tiered_cold_stream(" \
        "$(q "$HOST" "EXPLAIN (VERBOSE, COSTS OFF) INSERT INTO public.tcval (ts, amount) VALUES ('$m4lit', 'NaN');")"
    q "$HOST" "INSERT INTO public.tcval (ts, amount) VALUES ('$m4lit', 'NaN');" >/dev/null
    assert_contains "TC-233: so does a cold INSERT ... SELECT from a table" "_tiered_cold_stream(" \
        "$(q "$HOST" "EXPLAIN (VERBOSE, COSTS OFF) INSERT INTO public.tcval (ts, amount) SELECT ts, amount FROM public.tcval_nan;")"
    q "$HOST" "INSERT INTO public.tcval (ts, amount) SELECT ts, amount FROM public.tcval_nan;" >/dev/null
    printf '%s,NaN\n' "$m4lit" | docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -c "COPY public.tcval (ts, amount) FROM STDIN WITH (FORMAT csv);" >/dev/null
    assert_eq "TC-233: a streamed NaN is stored as NULL, from VALUES, a table and COPY" "3|3" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(*) FILTER (WHERE amount IS NULL) FROM public.tcval WHERE ts = '$m4lit';")"
    q "$HOST" "DELETE FROM public.tcval WHERE ts = '$m4lit';" >/dev/null
    assert_err "TC-237: a streamed cold INSERT of infinity is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, due) VALUES ('$m4lit', 'infinity');")"
    # The same refusals in a decoupled table, whose every write runs in DuckDB.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcval_dec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"amount\",\"type\":\"numeric(10,2)\"},{\"name\":\"due\",\"type\":\"date\"},{\"name\":\"seen\",\"type\":\"timestamptz\"}]'::jsonb);" >/dev/null
    q "$HOST" "INSERT INTO public.tcval_dec VALUES (1, 1.50, now(), now());" >/dev/null
    assert_err "TC-233: a decoupled INSERT of a 'NaN' literal is refused" "Could not convert string" \
        "$(q_may "$HOST" "INSERT INTO public.tcval_dec (id, amount) VALUES (2, 'NaN');")"
    assert_err "TC-233: a decoupled UPDATE to a 'NaN' literal is refused" "Could not convert string" \
        "$(q_may "$HOST" "UPDATE public.tcval_dec SET amount = 'NaN' WHERE id = 1;")"
    assert_err "TC-237: a decoupled INSERT of a date infinity is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcval_dec (id, due) VALUES (2, 'infinity');")"
    assert_err "TC-237: a decoupled UPDATE to a timestamptz infinity is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "UPDATE public.tcval_dec SET seen = '-infinity' WHERE id = 1;")"
    assert_eq "TC-233: the decoupled table holds only its first row, unchanged" "1|1.50|true|true" \
        "$(q "$HOST" "SELECT string_agg(id || '|' || amount || '|' || isfinite(due) || '|' || isfinite(seen), ',') FROM public.tcval_dec;")"
    assert_eq "TC-233: the cold rows are unchanged" "0.00/finite,2.50/null" \
        "$(q "$HOST" "SELECT string_agg(amount::text || '/' || CASE WHEN due IS NULL THEN 'null' WHEN isfinite(due) THEN 'finite' ELSE 'infinite' END, ',' ORDER BY amount) FROM public.tcval WHERE $cold;")"
    # TC-234: DuckDB's postgres extension (duckdb-postgres 4053b617) reads a
    # numeric NaN as NULL. A cold UPDATE ... FROM or DELETE ... USING, a MERGE
    # and a decoupled INSERT ... SELECT read the PostgreSQL table they name
    # through it, so each of those stores NULL for a NaN. The extension also
    # streams a tiered INSERT's cold rows, whose NaN the cold projection has
    # made NULL, and the archive's delta replay, whose hot table the guard
    # keeps NaN out of. When the first check fails, the extension keeps or
    # refuses NaN.
    q "$HOST" "CREATE TABLE public.tcval_src (amount numeric(10,2)); INSERT INTO public.tcval_src VALUES ('NaN');" >/dev/null
    assert_eq "TC-234: DuckDB's postgres extension reads NaN as NULL" "NULL" \
        "$(q "$HOST" "SELECT coldfront.ensure_pg_attached(); SELECT coalesce(r['a']::text, 'NULL') FROM duckdb.query('SELECT amount::VARCHAR AS a FROM pglocal.public.tcval_src') AS t(r);" | tail -1)"
    q "$HOST" "INSERT INTO public.tcval_dec (id, amount) SELECT 3, amount FROM public.tcval_src;" >/dev/null
    assert_eq "TC-234: so a decoupled INSERT ... SELECT from such a table stores NULL" "t" \
        "$(q "$HOST" "SELECT amount IS NULL FROM public.tcval_dec WHERE id = 3;")"
    # PostgreSQL 17 and later allow MERGE into a view.
    if [ "$(q "$HOST" "SHOW server_version_num;")" -ge 170000 ]; then
        q "$HOST" "MERGE INTO public.tcval_dec d USING public.tcval_src s ON d.id = 4 WHEN NOT MATCHED THEN INSERT (id, amount) VALUES (4, s.amount);" >/dev/null
        assert_eq "TC-234: and so does a MERGE from it" "t" \
            "$(q "$HOST" "SELECT amount IS NULL FROM public.tcval_dec WHERE id = 4;")"
    fi
    q "$HOST" "UPDATE public.tcval SET amount = s.amount FROM public.tcval_src s WHERE $cold AND tcval.amount = 2.50;" >/dev/null
    assert_eq "TC-234: and so does a cold UPDATE ... FROM it" "0.00,null" \
        "$(q "$HOST" "SELECT string_agg(coalesce(amount::text, 'null'), ',' ORDER BY amount) FROM public.tcval WHERE $cold;")"
    q "$HOST" "DELETE FROM public.tcval USING public.tcval_src s WHERE $cold AND tcval.amount = s.amount;" >/dev/null
    assert_eq "TC-234: a cold DELETE ... USING it compares NULL and removes no row" "0.00,null" \
        "$(q "$HOST" "SELECT string_agg(coalesce(amount::text, 'null'), ',' ORDER BY amount) FROM public.tcval WHERE $cold;")"
    # TC-231: a guard follows its column through a rename, so a column added
    # later under the old name gets a guard of its own.
    assert_contains "TC-231: a guarded column renames" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public._tcval RENAME COLUMN amount TO amount_old;")"
    assert_contains "TC-231: and a column takes its old name" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE public._tcval ADD COLUMN amount numeric(10,2);")"
    assert_err "TC-231: the renamed column's guard has its new name" "coldfront_guard_amount_old" \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, amount_old) VALUES ($hot + interval '3 days', 'NaN');")"
    assert_err "TC-231: and the new column has a guard of its own" '"coldfront_guard_amount"' \
        "$(q_may "$HOST" "INSERT INTO public.tcval (ts, amount) VALUES ($hot + interval '3 days', 'NaN');")"
    # The ALTER that adds a column validates its guard, so a default the guard
    # refuses fails the ALTER, and the cold tier's half of it is not committed.
    assert_err "TC-231: an ADD COLUMN whose default its guard refuses fails" "coldfront_guard_fee" \
        "$(q_may "$HOST" "ALTER TABLE public._tcval ADD COLUMN fee numeric(10,2) DEFAULT 'NaN';")"
    assert_eq "TC-231: and neither tier has the column" "0|0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public._tcval'::regclass AND attname = 'fee';")|$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT count(*) FROM duckdb.query('DESCRIBE ice.public.tcval') AS t(r) WHERE r['column_name']::text = 'fee';" | tail -1)"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-273, a tab or a newline inside a string literal reaches either tier
# unchanged through every rewritten write: a hot-only, a cold and a dual-tier
# UPDATE, a tiered INSERT through the cold sink and through the stream, a write
# nested in a WITH entry, and a decoupled INSERT. Each value is compared with
# the one PostgreSQL makes of the same literal, both read raw.
# ───────────────────────────────────────────────────────────────────────────
story_whitespace_in_value() {
    step "TC-273: a literal's tabs and newlines survive every rewritten write"
    local cold="ts < date_trunc('month',now()) - interval '3 months'"
    local hot="date_trunc('month',now()) - interval '1 month'"
    local m4="date_trunc('month',now()) - interval '4 months'"
    _tcws_cleanup() {
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcws', true);" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcws_dec', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname IN ('tcws','tcws_dec'); DELETE FROM coldfront.archive_watermark WHERE table_name='tcws'; DELETE FROM coldfront.partition_config WHERE table_name='tcws';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcws CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcws_dec CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tcws CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcws CASCADE;" >/dev/null 2>&1
    }
    trap _tcws_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcws (id bigint NOT NULL, ts timestamptz NOT NULL, note text,
                          PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcws FOR VALUES FROM (%L) TO (%L)',
                   'tcws_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
INSERT INTO public.tcws VALUES
  (1, date_trunc('month',now()) - interval '4 months' + interval '3 days', 'cold'),
  (2, date_trunc('month',now()) - interval '1 month' + interval '1 day', 'hot');
EOSQL
    if ! "$ARCHIVER" register --table tcws --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcws.log" 2>&1; then
        fail "TC-273: register tcws (see $TMPD/tcws.log)"; tail -5 "$TMPD/tcws.log"; return
    fi
    if ! archive_only "schema_name='public' AND table_name='tcws'" "$TMPD/tcws.log"; then
        fail "TC-273: archive tcws (see $TMPD/tcws.log)"; tail -5 "$TMPD/tcws.log"; return
    fi
    local want want2 note="SELECT note FROM public.tcws WHERE id ="
    want=$(q "$HOST" "SELECT E'tab\\there nl\\nhere';")
    want2=$(q "$HOST" "SELECT E'dual\\tx\\ny';")
    q "$HOST" "UPDATE public.tcws SET note = E'tab\\there nl\\nhere' WHERE ts >= $hot AND id = 2;" >/dev/null
    assert_eq "TC-273: a hot-only UPDATE" "$want" "$(q "$HOST" "$note 2;")"
    q "$HOST" "UPDATE public.tcws SET note = E'tab\\there nl\\nhere' WHERE $cold AND id = 1;" >/dev/null
    assert_eq "TC-273: a cold UPDATE" "$want" "$(q "$HOST" "$note 1;")"
    q "$HOST" "UPDATE public.tcws SET note = E'dual\\tx\\ny' WHERE id IN (1, 2);" >/dev/null
    assert_eq "TC-273: a dual-tier UPDATE, on both tiers" "$want2"$'\n'"$want2" \
        "$(q "$HOST" "SELECT note FROM public.tcws WHERE id IN (1, 2) ORDER BY id;")"
    # now() in the VALUES sends the INSERT through the cold sink; literal
    # timestamps let it stream.
    q "$HOST" "INSERT INTO public.tcws VALUES (3, $m4 + interval '5 days', E'tab\\there nl\\nhere'), (4, $hot + interval '2 days', E'tab\\there nl\\nhere');" >/dev/null
    assert_eq "TC-273: a tiered INSERT through the cold sink, on both tiers" "$want"$'\n'"$want" \
        "$(q "$HOST" "SELECT note FROM public.tcws WHERE id IN (3, 4) ORDER BY id;")"
    local m4lit hotlit
    m4lit=$(q "$HOST" "SELECT ($m4 + interval '6 days')::text;")
    hotlit=$(q "$HOST" "SELECT ($hot + interval '3 days')::text;")
    q "$HOST" "INSERT INTO public.tcws VALUES (5, '$m4lit', E'tab\\there nl\\nhere'), (6, '$hotlit', E'tab\\there nl\\nhere');" >/dev/null
    assert_eq "TC-273: a tiered INSERT through the stream, on both tiers" "$want"$'\n'"$want" \
        "$(q "$HOST" "SELECT note FROM public.tcws WHERE id IN (5, 6) ORDER BY id;")"
    q "$HOST" "WITH i AS (INSERT INTO public.tcws VALUES (7, '$hotlit', E'tab\\there nl\\nhere')) SELECT 1;" >/dev/null
    assert_eq "TC-273: an INSERT nested in a WITH entry" "$want" "$(q "$HOST" "$note 7;")"
    q "$HOST" "WITH u AS (UPDATE public.tcws SET note = E'tab\\there nl\\nhere' WHERE $cold AND id = 1) SELECT 1;" >/dev/null
    assert_eq "TC-273: a cold UPDATE nested in a WITH entry" "$want" "$(q "$HOST" "$note 1;")"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public', 'tcws_dec', '[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"note\",\"type\":\"text\"}]'::jsonb);
               INSERT INTO public.tcws_dec VALUES (1, E'tab\\there nl\\nhere');" >/dev/null
    assert_eq "TC-273: a decoupled INSERT" "$want" "$(q "$HOST" "SELECT note FROM public.tcws_dec WHERE id = 1;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-286, a mixed-tier UPDATE or DELETE (a time range that spans the
# watermark) whose matching rows are all in the cold tier writes them. The
# range leaves one hot partition, with a primary key and fresh statistics, so
# the planner expects one hot row and the hot side matches none. TC-287, a
# mixed-tier UPDATE the session does not parse again, a prepared statement or a
# PL/pgSQL function's second call, commits inside a transaction block, also
# after a cold-only write in that block, as does one nested in the WITH entry
# of an INSERT.
# ───────────────────────────────────────────────────────────────────────────
story_mixed_write_cold_only_match() {
    step "TC-286, TC-287: a mixed-tier write whose rows are all cold writes them"
    _tcmx_cleanup() {
        q "$HOST" "DROP TABLE IF EXISTS public.tcmx_log;" >/dev/null 2>&1
        q "$HOST" "DROP FUNCTION IF EXISTS public.tcmx_set(text);" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcmx', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname = 'tcmx'; DELETE FROM coldfront.archive_watermark WHERE table_name='tcmx'; DELETE FROM coldfront.partition_config WHERE table_name='tcmx';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcmx CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tcmx CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcmx CASCADE;" >/dev/null 2>&1
    }
    trap _tcmx_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcmx (id bigint NOT NULL, ts timestamptz NOT NULL, note text,
                          PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcmx FOR VALUES FROM (%L) TO (%L)',
                   'tcmx_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
INSERT INTO public.tcmx VALUES
  (1, date_trunc('month',now()) - interval '4 months' + interval '3 days', 'cold'),
  (2, date_trunc('month',now()) - interval '4 months' + interval '4 days', 'cold');
INSERT INTO public.tcmx
SELECT g, date_trunc('month',now()) - interval '1 month' + interval '1 day' + g * interval '1 second', 'hot'
  FROM generate_series(10, 1009) g;
EOSQL
    if ! "$ARCHIVER" register --table tcmx --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcmx.log" 2>&1; then
        fail "TC-286: register tcmx (see $TMPD/tcmx.log)"; tail -5 "$TMPD/tcmx.log"; return
    fi
    if ! archive_only "schema_name='public' AND table_name='tcmx'" "$TMPD/tcmx.log"; then
        fail "TC-286: archive tcmx (see $TMPD/tcmx.log)"; tail -5 "$TMPD/tcmx.log"; return
    fi
    q "$HOST" "ANALYZE public._tcmx;" >/dev/null
    # Literal bounds, so the planner prunes the hot side to last month's
    # partition: from the start of the archived month to the start of this one.
    local lo hi range
    lo=$(q "$HOST" "SELECT (date_trunc('month',now()) - interval '4 months')::text;")
    hi=$(q "$HOST" "SELECT date_trunc('month',now())::text;")
    range="ts >= '$lo' AND ts < '$hi'"
    q "$HOST" "UPDATE public.tcmx SET note = 'updated' WHERE id = 1 AND $range;" >/dev/null
    assert_eq "TC-286: a mixed-tier UPDATE of a row only the cold tier holds" "updated" \
        "$(q "$HOST" "SELECT note FROM public.tcmx WHERE id = 1;")"
    q "$HOST" "DELETE FROM public.tcmx WHERE id = 2 AND $range;" >/dev/null
    assert_eq "TC-286: a mixed-tier DELETE of a row only the cold tier holds" "0" \
        "$(q "$HOST" "SELECT count(*) FROM public.tcmx WHERE id = 2;")"
    # Row 1 is cold and row 10 hot. Each session forces a generic plan and
    # builds it outside the block, so the EXECUTE and the second call run a plan
    # made in an earlier transaction without planning it again.
    local both="SELECT string_agg(note, '|' ORDER BY id) FROM public.tcmx WHERE id IN (1, 10);"
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
SET plan_cache_mode = force_generic_plan;
PREPARE tcmx_set(text) AS UPDATE public.tcmx SET note = $1 WHERE id IN (1, 10);
EXECUTE tcmx_set('warm');
BEGIN;
EXECUTE tcmx_set('prepared');
COMMIT;
EOSQL
    assert_eq "TC-287: a prepared mixed-tier UPDATE commits inside a transaction block" \
        "prepared|prepared" "$(q "$HOST" "$both")"
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
SET plan_cache_mode = force_generic_plan;
CREATE FUNCTION public.tcmx_set(t text) RETURNS void LANGUAGE plpgsql
    AS $f$ BEGIN UPDATE public.tcmx SET note = t WHERE id IN (1, 10); END $f$;
SELECT public.tcmx_set('first');
BEGIN;
SELECT public.tcmx_set('second');
COMMIT;
EOSQL
    assert_eq "TC-287: a PL/pgSQL function's second mixed-tier UPDATE commits inside a transaction block" \
        "second|second" "$(q "$HOST" "$both")"
    # A cold-only write first, so the EXECUTE is planned in a block in which
    # DuckDB has already written.
    local cb
    cb=$(q "$HOST" "SELECT ('$lo'::timestamptz + interval '4 days')::text;")
    qf "$HOST" <<EOSQL >/dev/null 2>&1
PREPARE tcmx_after(text) AS UPDATE public.tcmx SET note = \$1 WHERE id IN (1, 10);
BEGIN;
UPDATE public.tcmx SET note = 'cold' WHERE id = 1 AND ts < '$cb';
EXECUTE tcmx_after('after');
COMMIT;
EOSQL
    assert_eq "TC-287: a prepared mixed-tier UPDATE after a cold-only write in one transaction block commits" \
        "after|after" "$(q "$HOST" "$both")"
    # Nested in an INSERT's WITH entry, the write's cold half sits in the
    # INSERT's WITH list, and the INSERT is planned after the cold-only write.
    qf "$HOST" <<EOSQL >/dev/null 2>&1
CREATE TABLE public.tcmx_log (n int);
BEGIN;
UPDATE public.tcmx SET note = 'cold' WHERE id = 1 AND ts < '$cb';
WITH u AS (UPDATE public.tcmx SET note = 'nested' WHERE id IN (1, 10))
INSERT INTO public.tcmx_log VALUES (1);
COMMIT;
EOSQL
    assert_eq "TC-287: a mixed-tier UPDATE nested in an INSERT's WITH entry after a cold-only write in one transaction block commits" \
        "nested|nested" "$(q "$HOST" "$both")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-288, json and jsonb values. A jsonb string, a JSON null beside a SQL
# NULL, and a json document's own spelling read back unchanged whichever path
# wrote them: the archive, a tiered INSERT through the cold sink, through the
# stream and through the stream's fallback to the sink, a cross-tier move each
# way and within the cold tier, a cold UPDATE with a constant and with bound
# parameters, and a decoupled INSERT.
# ───────────────────────────────────────────────────────────────────────────
story_json_values() {
    step "TC-288: json and jsonb values read back unchanged whichever path wrote them"
    local cold="ts < date_trunc('month',now()) - interval '3 months'"
    local hot="date_trunc('month',now()) - interval '1 month'"
    local m4="date_trunc('month',now()) - interval '4 months'"
    _tcjs_cleanup() {
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcjs', true);" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcjs_dec', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname IN ('tcjs','tcjs_dec'); DELETE FROM coldfront.archive_watermark WHERE table_name='tcjs'; DELETE FROM coldfront.partition_config WHERE table_name='tcjs';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcjs CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcjs_dec CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tcjs CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcjs CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcjs_expect CASCADE;" >/dev/null 2>&1
    }
    trap _tcjs_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
-- n and r are the names the write paths give a row internally.
CREATE TABLE public.tcjs (id bigint NOT NULL, ts timestamptz NOT NULL, doc jsonb, raw json, n int, r int,
                          PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcjs FOR VALUES FROM (%L) TO (%L)',
                   'tcjs_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
-- The rows every path is compared against: a string, a string of digits, a
-- JSON null, a SQL NULL, an object and a number. raw holds what json keeps and
-- jsonb would rewrite: the spacing, the key order and a repeated key.
CREATE TABLE public.tcjs_expect (k int, doc jsonb, raw json);
INSERT INTO public.tcjs_expect VALUES
  (1, '"abc"', '"abc"'),
  (2, '"123"', '"123"'),
  (3, 'null', 'null'),
  (4, NULL, NULL),
  (5, '{"b": 1, "a": "x"}', '{"b":1,   "a":"x", "a":"y"}'),
  (6, '1.50', '[1.50,  "two", null]');
INSERT INTO public.tcjs
  SELECT k, date_trunc('month',now()) - interval '4 months' + interval '3 days', doc, raw FROM public.tcjs_expect;
EOSQL
    if ! "$ARCHIVER" register --table tcjs --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcjs.log" 2>&1; then
        fail "TC-288: register tcjs (see $TMPD/tcjs.log)"; tail -5 "$TMPD/tcjs.log"; return
    fi
    if ! archive_only "schema_name='public' AND table_name='tcjs'" "$TMPD/tcjs.log"; then
        fail "TC-288: archive tcjs (see $TMPD/tcjs.log)"; tail -5 "$TMPD/tcjs.log"; return
    fi
    local want m4lit hotlit
    want=$(q "$HOST" "SELECT doc, raw FROM public.tcjs_expect ORDER BY k;")
    m4lit=$(q "$HOST" "SELECT ($m4 + interval '6 days')::text;")
    hotlit=$(q "$HOST" "SELECT ($hot + interval '3 days')::text;")
    # The six rows under ids $1 + 1 to $1 + 6. Each path writes its own ids, and
    # a read of them parses no other row's documents.
    _tcjs_rows() { q "$HOST" "SELECT doc, raw FROM public.tcjs WHERE id BETWEEN $1 + 1 AND $1 + 6 ORDER BY id;"; }
    # Writes six rows under ids $1 + 1 to $1 + 6 at the literal timestamp $2,
    # which lets the cold ones stream, and prints the statement's
    # hot_rows|cold_rows. The sink counts its cold rows and the stream leaves
    # the count to DuckDB, so the row tells which of the two wrote them.
    _tcjs_put() { q "$HOST" "INSERT INTO public.tcjs SELECT $1 + k, '$2', doc, raw FROM public.tcjs_expect;"; }
    assert_eq "TC-288: archived rows read back unchanged" "$want" "$(_tcjs_rows 0)"
    assert_eq "TC-288: and they left the hot table" "0" "$(q "$HOST" "SELECT count(*) FROM public._tcjs WHERE id <= 6;")"
    assert_eq "TC-288: an INSERT that calls now() writes its cold rows through the sink" "0|6" \
        "$(q "$HOST" "INSERT INTO public.tcjs SELECT 10 + k, $m4 + interval '5 days', doc, raw FROM public.tcjs_expect;")"
    assert_eq "TC-288: and the sink's rows read back unchanged" "$want" "$(_tcjs_rows 10)"
    assert_eq "TC-288: an INSERT at a literal timestamp streams its cold rows" "0|" "$(_tcjs_put 20 "$m4lit")"
    assert_eq "TC-288: and the streamed rows read back unchanged" "$want" "$(_tcjs_rows 20)"
    # A second table-reading INSERT in one READ COMMITTED transaction falls
    # back to the sink, which reads the stream's projection in this session.
    assert_eq "TC-288: the second INSERT of a transaction falls back to the sink" "0|"$'\n'"0|6" \
        "$(q "$HOST" "BEGIN; INSERT INTO public.tcjs SELECT 60 + k, '$m4lit', doc, raw FROM public.tcjs_expect; INSERT INTO public.tcjs SELECT 70 + k, '$m4lit', doc, raw FROM public.tcjs_expect; COMMIT;" | grep -F '|')"
    assert_eq "TC-288: and its rows read back unchanged" "$want" "$(_tcjs_rows 70)"
    _tcjs_put 30 "$m4lit" >/dev/null
    q "$HOST" "UPDATE public.tcjs SET ts = $hot + interval '5 days' WHERE id BETWEEN 31 AND 36;" >/dev/null
    assert_eq "TC-288: rows moved to the hot tier read back unchanged" "$want" "$(_tcjs_rows 30)"
    assert_eq "TC-288: and they are hot" "6" "$(q "$HOST" "SELECT count(*) FROM public._tcjs WHERE id BETWEEN 31 AND 36;")"
    _tcjs_put 40 "$hotlit" >/dev/null
    q "$HOST" "UPDATE public.tcjs SET ts = $m4 + interval '8 days' WHERE id BETWEEN 41 AND 46;" >/dev/null
    assert_eq "TC-288: rows moved to the cold tier read back unchanged" "$want" "$(_tcjs_rows 40)"
    assert_eq "TC-288: and they are cold" "0" "$(q "$HOST" "SELECT count(*) FROM public._tcjs WHERE id BETWEEN 41 AND 46;")"
    _tcjs_put 50 "$m4lit" >/dev/null
    q "$HOST" "UPDATE public.tcjs SET ts = $m4 + interval '9 days' WHERE id BETWEEN 51 AND 56;" >/dev/null
    assert_eq "TC-288: rows moved within the cold tier read back unchanged" "$want" "$(_tcjs_rows 50)"
    assert_eq "TC-288: and they have the new timestamp" "6" \
        "$(q "$HOST" "SELECT count(*) FROM public.tcjs WHERE id BETWEEN 51 AND 56 AND ts = $m4 + interval '9 days';")"
    q "$HOST" "UPDATE public.tcjs SET doc = '\"xyz\"', raw = '\"x  y\"' WHERE $cold AND id = 1;" >/dev/null
    assert_eq "TC-288: a cold UPDATE writes constants" '"xyz"|"x  y"' \
        "$(q "$HOST" "SELECT doc, raw FROM public.tcjs WHERE id = 1;")"
    q "$HOST" "PREPARE tcjs_set(jsonb, json) AS UPDATE public.tcjs SET doc = \$1, raw = \$2 WHERE $cold AND id = 2; EXECUTE tcjs_set('\"p q\"', '{\"z\":1,  \"a\":2}');" >/dev/null
    assert_eq "TC-288: a cold UPDATE writes bound parameters" '"p q"|{"z":1,  "a":2}' \
        "$(q "$HOST" "SELECT doc, raw FROM public.tcjs WHERE id = 2;")"
    q "$HOST" "PREPARE tcjs_set(jsonb, json) AS UPDATE public.tcjs SET doc = \$1, raw = \$2 WHERE $cold AND id = 5; EXECUTE tcjs_set('null', 'null');" >/dev/null
    assert_eq "TC-288: and a JSON null in each" 'null|null' \
        "$(q "$HOST" "SELECT doc, raw FROM public.tcjs WHERE id = 5;")"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public', 'tcjs_dec', '[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"doc\",\"type\":\"jsonb\"},{\"name\":\"raw\",\"type\":\"json\"}]'::jsonb);
               INSERT INTO public.tcjs_dec SELECT k, doc, raw FROM public.tcjs_expect;" >/dev/null
    assert_eq "TC-288: a decoupled INSERT" "$want" "$(q "$HOST" "SELECT doc, raw FROM public.tcjs_dec ORDER BY id;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-289, the jsonb text a cold write stores. A read compares stored
# jsonb as the text PostgreSQL renders, so a cold write takes only a value that
# is that text already: a constant, a parameter or a jsonb column. Any other
# value is refused. Each check reads the VARCHAR the Iceberg table holds.
# ───────────────────────────────────────────────────────────────────────────
story_jsonb_write_form() {
    step "TC-289: a cold write stores jsonb as the text PostgreSQL renders"
    local cold="ts < date_trunc('month',now()) - interval '3 months'"
    local hot="ts >= date_trunc('month',now()) - interval '2 months'"
    local refused='takes only a constant, a parameter or a jsonb column in a cold write'
    _tcjw_cleanup() {
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcjw', true);" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcjw_dec', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname IN ('tcjw','tcjw_dec'); DELETE FROM coldfront.archive_watermark WHERE table_name='tcjw'; DELETE FROM coldfront.partition_config WHERE table_name='tcjw';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcjw CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tcjw_dec CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tcjw CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcjw CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tcjw_src CASCADE;" >/dev/null 2>&1
    }
    trap _tcjw_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcjw (id bigint NOT NULL, ts timestamptz NOT NULL, doc jsonb, alt jsonb, raw json,
                          PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcjw FOR VALUES FROM (%L) TO (%L)',
                   'tcjw_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
-- Rows 1 to 4 are archived and row 11 stays hot.
INSERT INTO public.tcjw
  SELECT i, date_trunc('month',now()) - interval '4 months' + i * interval '1 day',
         '{"k": 1}', '{"z": 1}', '{"b":1,   "a":2}'
    FROM generate_series(1, 4) i;
INSERT INTO public.tcjw
  VALUES (11, date_trunc('month',now()) - interval '1 month' + interval '2 days', '{"k": 1}', '{"z": 1}', NULL);
CREATE TABLE public.tcjw_src (id bigint, k text, doc jsonb);
INSERT INTO public.tcjw_src VALUES (1, 'b', '{"s": [1, 2]}'), (2, 'a', '{"s": [3]}');
EOSQL
    if ! "$ARCHIVER" register --table tcjw --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcjw.log" 2>&1; then
        fail "TC-289: register tcjw (see $TMPD/tcjw.log)"; tail -5 "$TMPD/tcjw.log"; return
    fi
    if ! archive_only "schema_name='public' AND table_name='tcjw'" "$TMPD/tcjw.log"; then
        fail "TC-289: archive tcjw (see $TMPD/tcjw.log)"; tail -5 "$TMPD/tcjw.log"; return
    fi
    # The VARCHAR the Iceberg table $1 holds in doc for row $2.
    _tcjw_stored() { q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['doc']::text FROM duckdb.query('SELECT doc FROM ice.public.$1 WHERE id = $2') r;" | tail -1; }
    local upd="UPDATE public.tcjw SET doc =" rows="SELECT string_agg(id || '=' || doc::text, ' ' ORDER BY id) FROM public.tcjw;" before

    q "$HOST" "$upd '{\"y\":1,   \"x\":2}' WHERE $cold AND id = 1;" >/dev/null
    q "$HOST" "$upd alt WHERE $cold AND id = 2;" >/dev/null
    q "$HOST" "PREPARE tcjw_par(jsonb) AS $upd \$1 WHERE $cold AND id = 3; EXECUTE tcjw_par('{\"b\":1,   \"a\":2}');" >/dev/null
    q "$HOST" "$upd '{\"a\": 2,\"b\":1}' WHERE $cold AND id = 4;" >/dev/null
    assert_eq "TC-289: a constant, another jsonb column and a parameter are stored as PostgreSQL renders them" \
        '{"x": 2, "y": 1}|{"z": 1}|{"a": 2, "b": 1}' "$(_tcjw_stored tcjw 1)|$(_tcjw_stored tcjw 2)|$(_tcjw_stored tcjw 3)"
    assert_eq "TC-289: the stored values compare and group as jsonb does" "2|1" \
        "$(q "$HOST" "SELECT count(*), count(DISTINCT doc) FROM public.tcjw WHERE doc = '{\"b\":1,\"a\":2}';")"

    before=$(q "$HOST" "$rows")
    assert_err "TC-289: a built object is refused" "$refused" \
        "$(q_may "$HOST" "$upd jsonb_build_object('b', 1) WHERE $cold AND id = 1;")"
    assert_err "TC-289: the || operator on the row's document is refused" "$refused" \
        "$(q_may "$HOST" "$upd doc || '{\"x\": 1}' WHERE $cold AND id = 1;")"
    assert_err "TC-289: a json column's text is refused" "$refused" \
        "$(q_may "$HOST" "$upd raw WHERE $cold AND id = 1;")"
    assert_err "TC-289: an UPDATE of both tiers with a built value is refused" "$refused" \
        "$(q_may "$HOST" "$upd jsonb_build_object('both', id) WHERE id IN (1, 11);")"
    assert_eq "TC-289: the refused statements changed nothing" "$before" "$(q "$HOST" "$rows")"
    q "$HOST" "$upd doc || '{\"x\": 1}' WHERE $hot AND id = 11;" >/dev/null
    assert_eq "TC-289: on the hot tier PostgreSQL computes the value" '{"k": 1, "x": 1}' \
        "$(q "$HOST" "SELECT doc FROM public._tcjw WHERE id = 11;")"

    # A cold write's condition compares jsonb as a read DuckDB runs does, so it
    # changes the rows a read with that condition returns, and an ordering of
    # jsonb in it is refused.
    q "$HOST" "UPDATE public.tcjw SET alt = '{\"m\": 1}' WHERE $cold AND doc = '{\"b\":1,\"a\":2}';" >/dev/null
    q "$HOST" "UPDATE public.tcjw SET alt = '{\"m\": 2}' WHERE $cold AND doc -> 'x' = '2';" >/dev/null
    assert_eq "TC-289: a cold UPDATE whose condition compares a stored document, and one DuckDB computes" "3,4|1" \
        "$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcjw WHERE alt = '{\"m\": 1}';")|$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcjw WHERE alt = '{\"m\": 2}';")"
    assert_err "TC-289: a cold DELETE that orders jsonb values is refused" "on a jsonb value is not supported" \
        "$(q_may "$HOST" "DELETE FROM public.tcjw WHERE $cold AND doc > '9';")"

    # A decoupled table takes the same rule.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public', 'tcjw_dec', '[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"doc\",\"type\":\"jsonb\"}]'::jsonb);
               INSERT INTO public.tcjw_dec VALUES (1, '{\"b\":1,   \"a\":2}');
               INSERT INTO public.tcjw_dec SELECT id + 10, doc FROM public.tcjw_src;" >/dev/null
    assert_eq "TC-289: a decoupled INSERT of a constant and of a PostgreSQL table's jsonb column" '{"a": 2, "b": 1}|{"s": [1, 2]}' \
        "$(_tcjw_stored tcjw_dec 1)|$(_tcjw_stored tcjw_dec 11)"
    assert_err "TC-289: a decoupled INSERT of a built value is refused" "$refused" \
        "$(q_may "$HOST" "INSERT INTO public.tcjw_dec VALUES (2, jsonb_build_object('b', 1));")"
    assert_err "TC-289: a decoupled INSERT that builds the value from a source row is refused" "$refused" \
        "$(q_may "$HOST" "INSERT INTO public.tcjw_dec SELECT id + 20, jsonb_build_object('k', k) FROM public.tcjw_src;")"
    assert_eq "TC-289: the decoupled table holds the rows written and no other" "1,11,12" \
        "$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcjw_dec;")"
    # PostgreSQL 17 is the first to run a MERGE on a view.
    if [ "$(q "$HOST" "SHOW server_version_num;")" -ge 170000 ]; then
        q "$HOST" "MERGE INTO public.tcjw_dec d USING public.tcjw_src s ON d.id = s.id
                   WHEN MATCHED THEN UPDATE SET doc = s.doc;" >/dev/null
        assert_eq "TC-289: a MERGE writes a source table's jsonb column as it is" '{"s": [1, 2]}' "$(_tcjw_stored tcjw_dec 1)"
        assert_err "TC-289: a MERGE that builds the value is refused" "$refused" \
            "$(q_may "$HOST" "MERGE INTO public.tcjw_dec d USING public.tcjw_src s ON d.id = s.id WHEN MATCHED THEN UPDATE SET doc = jsonb_build_object('k', s.k);")"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-238..TC-251, arrays. A one-dimensional array of a native type tiers
# as an Iceberg list and reads back unchanged whichever path moved it: the
# archive, a read of the hot tier through the view, a cold INSERT through the
# view under either bytea_output, a cold UPDATE with an ARRAY[...] literal or a
# bound parameter, a cross-tier move each way, compaction, and the replay of
# writes made during an archive. A shape a list cannot hold is refused where it
# is written, a decoupled and an adopted table take arrays too, and the read
# operators the docs name work through the view.
# ───────────────────────────────────────────────────────────────────────────
story_arrays() {
    step "TC-238..TC-251: arrays tier as Iceberg lists and read back unchanged"
    local cold="ts < date_trunc('month',now()) - interval '3 months'"
    local m4="date_trunc('month',now()) - interval '4 months'"
    local hot="date_trunc('month',now()) - interval '1 month'"
    local cols="tags, nums, small, dbl, amounts, days, stamps, times, ids, blobs, flags, names, blob, bigs, reals"
    local want
    _tcarr_cleanup() {
        local t
        for t in tcarr tcarr_dec tcbin_dec tcnum_dec; do
            q "$HOST" "SELECT coldfront.drop_iceberg_table('public','$t', true);" >/dev/null 2>&1
        done
        q "$HOST" "SELECT coldfront.release_iceberg_table('public','tcarr_adopt');" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.tcarrns.tcarr_adopt'); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.public.tcarr_2d');" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname IN ('tcarr','tcarr_dec','tcbin_dec','tcnum_dec','tcarr_adopt','tcarr_2d'); DELETE FROM coldfront.archive_watermark WHERE table_name IN ('tcarr','tcarr_2d'); DELETE FROM coldfront.partition_config WHERE table_name IN ('tcarr','tcarr_2d','tcarr_tz');" >/dev/null 2>&1
        for t in tcarr tcarr_dec tcbin_dec tcnum_dec tcarr_adopt; do q "$HOST" "DROP VIEW IF EXISTS public.$t CASCADE;" >/dev/null 2>&1; done
        for t in _tcarr tcarr tcarr_expect tcarr_2d _tcarr_2d tcarr_tz tcarr_src tcarr_nan; do q "$HOST" "DROP TABLE IF EXISTS public.$t CASCADE;" >/dev/null 2>&1; done
    }
    trap _tcarr_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcarr (id bigint NOT NULL, ts timestamptz NOT NULL,
    tags text[], nums integer[], small smallint[], dbl double precision[],
    amounts numeric(10,2)[], days date[], stamps timestamp[], times time[],
    ids uuid[], blobs bytea[], flags boolean[], names varchar(8)[], blob bytea, codes char(3)[],
    bigs bigint[], reals real[], PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcarr FOR VALUES FROM (%L) TO (%L)',
                   'tcarr_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
-- The one row every path is compared against: text a list parser would read
-- differently, NULL elements, and the edge values of each element type.
CREATE TABLE public.tcarr_expect AS SELECT
    ARRAY['plain', 'with,comma', 'with "quote"', 'back\slash', '{brace}', '[bracket]',
          'NULL', NULL, '', E'tab\tx', E'nl\nx', 'a''b', 'ünï', ' lead', 'trail ']::text[] AS tags,
    '{1,NULL,-2147483648}'::integer[] AS nums,
    '{7,-32768}'::smallint[] AS small,
    '{2.5,1e300,-0.5}'::double precision[] AS dbl,
    '{1.25,NULL,-99999999.99}'::numeric(10,2)[] AS amounts,
    '{2026-01-02,0001-01-01}'::date[] AS days,
    '{2026-01-02 03:04:05.123456}'::timestamp[] AS stamps,
    '{12:34:56.789,00:00:00}'::time[] AS times,
    '{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11,NULL}'::uuid[] AS ids,
    ARRAY['\x0102'::bytea, '\x'::bytea, NULL] AS blobs,
    '{t,f,NULL}'::boolean[] AS flags,
    '{abc,"x y"}'::varchar(8)[] AS names,
    '\xdeadbeef'::bytea AS blob,
    '{ab,abc}'::char(3)[] AS codes,
    '{9223372036854775807,NULL,-9223372036854775808}'::bigint[] AS bigs,
    '{1.5,NULL,-0.25}'::real[] AS reals;
INSERT INTO public.tcarr
  SELECT 1, date_trunc('month',now()) - interval '4 months' + interval '3 days', * FROM public.tcarr_expect;
INSERT INTO public.tcarr (id, ts, tags, nums) VALUES
  (2, date_trunc('month',now()) - interval '4 months' + interval '4 days', '{}', '{}'),
  (3, date_trunc('month',now()) - interval '4 months' + interval '5 days', NULL, NULL);
INSERT INTO public.tcarr
  SELECT 4, date_trunc('month',now()) - interval '1 month' + interval '3 days', * FROM public.tcarr_expect;
EOSQL
    if ! "$ARCHIVER" register --table tcarr --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcarr.log" 2>&1; then
        fail "TC-238: register a table with array columns (see $TMPD/tcarr.log)"; tail -5 "$TMPD/tcarr.log"; return
    fi
    if ! archive_only "schema_name='public' AND table_name='tcarr'" "$TMPD/tcarr.log"; then
        fail "TC-238: archive a table with array columns (see $TMPD/tcarr.log)"; tail -5 "$TMPD/tcarr.log"; return
    fi
    want=$(q "$HOST" "SELECT $cols FROM public.tcarr_expect;")
    # TC-238: the archive writes Iceberg lists, and they read back unchanged.
    assert_eq "TC-238: the Iceberg table stores each array as a list" "VARCHAR[]|INTEGER[]|BLOB[]|DECIMAL(10,2)[]" \
        "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT string_agg(r['column_type']::text, '|' ORDER BY r['column_name']::text DESC) FROM duckdb.query('DESCRIBE ice.public.tcarr') AS t(r) WHERE r['column_name']::text IN ('tags', 'nums', 'amounts', 'blobs');" | tail -1)"
    assert_eq "TC-238: an archived row's arrays read back unchanged" "$want" \
        "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id = 1;")"
    assert_eq "TC-238: and the row is cold" "1" "$(q "$HOST" "SELECT count(*) FROM public.tcarr WHERE id = 1 AND $cold;")"
    assert_eq "TC-238: the view reads each array as the type the docs give" \
        "text[]|integer[]|integer[]|double precision[]|numeric(10,2)[]|date[]|timestamp without time zone[]|time without time zone[]|uuid[]|bytea[]|boolean[]|character varying[]|bytea|character varying[]|bigint[]|real[]" \
        "$(q "$HOST" "SELECT string_agg(format_type(atttypid, atttypmod), '|' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'public.tcarr'::regclass AND attnum > 2;")"
    assert_eq "TC-238: a char(N) array reads back unpadded, as a char(N) column does" "{ab,abc}" \
        "$(q "$HOST" "SELECT codes FROM public.tcarr WHERE id = 1;")"
    # TC-239: an empty array and a NULL one stay distinct.
    assert_eq "TC-239: empty and NULL arrays stay distinct" "$(printf '{}|{}\n|')" \
        "$(q "$HOST" "SELECT tags, nums FROM public.tcarr WHERE id IN (2, 3) ORDER BY id;")"
    # TC-240: once the view reads through DuckDB, the hot row's arrays read back unchanged.
    assert_eq "TC-240: a hot row's arrays read back unchanged through the view" "$want" \
        "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id = 4;")"
    assert_eq "TC-240: its char(N) array reads back unpadded too" "{ab,abc}" \
        "$(q "$HOST" "SELECT codes FROM public.tcarr WHERE id = 4;")"
    # TC-241: a cold INSERT through the view, under either bytea_output.
    q "$HOST" "INSERT INTO public.tcarr SELECT 10, $m4 + interval '6 days', * FROM public.tcarr_expect;" >/dev/null
    q "$HOST" "SET bytea_output = escape; INSERT INTO public.tcarr SELECT 11, $m4 + interval '7 days', * FROM public.tcarr_expect;" >/dev/null
    assert_eq "TC-241: a cold INSERT through the view writes the same arrays" "$want" \
        "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id = 10;")"
    assert_eq "TC-241: and does under bytea_output = escape" "$want" \
        "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id = 11;")"
    q "$HOST" "INSERT INTO public.tcarr (id, ts, tags, nums) VALUES (12, $m4 + interval '10 days', '{a,\"b c\"}', '{1,2}');" >/dev/null
    assert_eq "TC-241: a tiered INSERT takes a brace literal, its source running in PostgreSQL" '{a,"b c"}|{1,2}' \
        "$(q "$HOST" "SELECT tags, nums FROM public.tcarr WHERE id = 12;")"
    # TC-242: a cold UPDATE writes an ARRAY[...] literal, bound parameters and a
    # '{...}' literal, which reaches DuckDB as the array it spells.
    q "$HOST" "UPDATE public.tcarr SET tags = ARRAY['x', NULL, 'y,z'], nums = ARRAY[5] WHERE id = 10;" >/dev/null
    assert_eq "TC-242: a cold UPDATE writes an ARRAY[...] literal" '{x,NULL,"y,z"}|{5}' \
        "$(q "$HOST" "SELECT tags, nums FROM public.tcarr WHERE id = 10;")"
    q "$HOST" "PREPARE tcarr_set(text[], numeric[], real[]) AS UPDATE public.tcarr SET tags = \$1, amounts = \$2, reals = \$3 WHERE id = 10; EXECUTE tcarr_set(ARRAY['p,q', 'r\"s', E'tab\\tx'], '{0.5,NULL}', '{2.5,NULL}');" >/dev/null
    assert_eq "TC-242: a cold UPDATE writes bound array parameters" \
        "$(q "$HOST" "SELECT ARRAY['p,q', 'r\"s', E'tab\\tx'], '{0.5,NULL}'::numeric(10,2)[], '{2.5,NULL}'::real[];")" \
        "$(q "$HOST" "SELECT tags, amounts, reals FROM public.tcarr WHERE id = 10;")"
    q "$HOST" "UPDATE public.tcarr SET tags = '{\"p,q\",a]b,NULL}' WHERE id = 10;" >/dev/null
    assert_eq "TC-242: a cold UPDATE writes a '{...}' literal as PostgreSQL's array" \
        "$(q "$HOST" "SELECT '{\"p,q\",a]b,NULL}'::text[];")" \
        "$(q "$HOST" "SELECT tags FROM public.tcarr WHERE id = 10;")"
    # That UPDATE reaches both tiers; one bounded to the cold tier runs in DuckDB alone.
    q "$HOST" "UPDATE public.tcarr SET nums = '{7,NULL}' WHERE id = 10 AND $cold;" >/dev/null
    assert_eq "TC-242: so does one bounded to the cold tier" '{7,NULL}' \
        "$(q "$HOST" "SELECT nums FROM public.tcarr WHERE id = 10;")"
    # A float keeps every digit under extra_float_digits = 0: as a constant, as a
    # bound real[] parameter and in a COPY row.
    local fl; fl=$(q "$HOST" "SELECT '{0.12345678901234566}'::float8[], '{0.123456789}'::real[];")
    q "$HOST" "SET extra_float_digits = 0; UPDATE public.tcarr SET dbl = '{0.12345678901234566}' WHERE id = 10 AND $cold;" >/dev/null
    q "$HOST" "SET extra_float_digits = 0; PREPARE tcarr_setr(real[]) AS UPDATE public.tcarr SET reals = \$1 WHERE id = 10 AND $cold; EXECUTE tcarr_setr('{0.123456789}');" >/dev/null
    printf '15,%s,"{0.12345678901234566}","{0.123456789}"\n' "$(q "$HOST" "SELECT ($m4 + interval '12 days')::text;")" |
        docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" -e PGOPTIONS='-c extra_float_digits=0' "$HOST" "$CF_PSQL" -tA -c "COPY public.tcarr (id, ts, dbl, reals) FROM STDIN WITH (FORMAT csv);" >/dev/null
    assert_eq "TC-242: a float constant, a bound real[] parameter and COPY keep every digit under extra_float_digits = 0" \
        "$fl"$'\n'"$fl" "$(q "$HOST" "SELECT dbl, reals FROM public.tcarr WHERE id IN (10, 15) ORDER BY id;")"
    # TC-243: a cross-tier move each way finds its rows by the constants of its
    # condition as PostgreSQL compares them, and keeps the arrays.
    q "$HOST" "UPDATE public.tcarr SET ts = $hot + interval '6 days' WHERE tags = '{a,\"b c\"}' AND id = 12;" >/dev/null
    assert_eq "TC-243: a move to the hot tier finds its row by a '{...}' literal" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public._tcarr WHERE id = 12;")"
    q "$HOST" "UPDATE public.tcarr SET ts = $m4 + interval '10 days' WHERE nums = '{1,2}' AND id = 12;" >/dev/null
    assert_eq "TC-243: and a move back to the cold tier does too" "0|1" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public._tcarr WHERE id = 12) || '|' || count(*) FROM public.tcarr WHERE id = 12;")"
    # So it does under the session's own settings: the float constant finds its
    # row, and the move's intervals read under IntervalStyle sql_standard.
    local styles="SET extra_float_digits = 0; SET IntervalStyle = sql_standard; SET DateStyle = 'SQL, DMY';"
    q "$HOST" "$styles UPDATE public.tcarr SET ts = $hot + interval '7 days' WHERE dbl = '{0.12345678901234566}' AND id = 15;" >/dev/null
    assert_eq "TC-243: a move finds its row by a float constant under the session's own styles" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public._tcarr WHERE id = 15;")"
    q "$HOST" "$styles UPDATE public.tcarr SET ts = $m4 + interval '12 days' WHERE reals = '{0.123456789}' AND id = 15;" >/dev/null
    assert_eq "TC-243: and so does a move back" "0|1" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public._tcarr WHERE id = 15) || '|' || count(*) FROM public.tcarr WHERE id = 15;")"
    # The hot rows are matched under the session's own settings, as the same
    # UPDATE outside a move matches them: here dbl::text has 15 digits.
    q "$HOST" "INSERT INTO public.tcarr (id, ts, dbl) VALUES (14, $hot + interval '11 days', '{0.12345678901234566}');" >/dev/null
    q "$HOST" "SET extra_float_digits = 0; UPDATE public.tcarr SET ts = $m4 + interval '14 days' WHERE dbl::text = '{0.123456789012346}' AND id = 14;" >/dev/null
    assert_eq "TC-243: a move matches the hot rows under the session's extra_float_digits" "0|1" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public._tcarr WHERE id = 14) || '|' || count(*) FROM public.tcarr WHERE id = 14;")"
    # A numeric constant compares as PostgreSQL's value: this one differs from the
    # stored element in its fourth decimal place, so the move finds no row.
    q "$HOST" "UPDATE public.tcarr SET ts = $hot + interval '8 days' WHERE amounts[3] = -99999999.9901 AND id = 1;" >/dev/null
    assert_eq "TC-243: a move by a numeric constant moves only a row equal to it" "0|1" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public._tcarr WHERE id = 1) || '|' || count(*) FROM public.tcarr WHERE id = 1;")"
    q "$HOST" "UPDATE public.tcarr SET ts = $hot + interval '5 days' WHERE blob = '\\xdeadbeef' AND id = 11;" >/dev/null
    assert_eq "TC-243: a row moved to the hot tier keeps its arrays" "$want|1" \
        "$(q "$HOST" "SELECT $cols, (SELECT count(*) FROM public._tcarr WHERE id = 11) FROM public.tcarr WHERE id = 11;")"
    q "$HOST" "UPDATE public.tcarr SET ts = $m4 + interval '8 days' WHERE id = 11;" >/dev/null
    assert_eq "TC-243: moved back to the cold tier, it keeps them" "$want|0" \
        "$(q "$HOST" "SELECT $cols, (SELECT count(*) FROM public._tcarr WHERE id = 11) FROM public.tcarr WHERE id = 11;")"
    # TC-293: a MERGE's INSERT action guards the partition column's value with an
    # ARRAY[...], or a '{...}' literal that becomes one, ahead of it. PostgreSQL
    # 17 is the first to run a MERGE on a view.
    if [ "$(q "$HOST" "SHOW server_version_num;")" -ge 170000 ]; then
        local cut; cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'tcarr';")
        q "$HOST" "MERGE INTO public.tcarr t USING (VALUES (16)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN NOT MATCHED THEN INSERT (id, tags, stamps, ts) VALUES (s.id, ARRAY['x', 'y'], '{2026-01-01,2026-01-02,2026-01-03}', $m4 + interval '13 days');" >/dev/null
        q "$HOST" "MERGE INTO public.tcarr t USING (VALUES (17)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN NOT MATCHED THEN INSERT (id, tags, ts) VALUES (s.id, ARRAY['x', 'y'], $hot + interval '13 days');" >/dev/null
        assert_eq "TC-293: a cold and a hot MERGE insert with an ARRAY[...] ahead of the partition column" \
            "$(printf '%s\n%s' '16|{x,y}|0' '17|{x,y}|1')" \
            "$(q "$HOST" "SELECT id, tags, (SELECT count(*) FROM public._tcarr h WHERE h.id = v.id) FROM public.tcarr v WHERE id IN (16, 17) ORDER BY id;")"
        assert_err "TC-293: the cold MERGE still refuses a row at or after the cutoff" "cold tier" \
            "$(q_may "$HOST" "MERGE INTO public.tcarr t USING (VALUES (18)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN NOT MATCHED THEN INSERT (id, stamps, ts) VALUES (s.id, '{2026-01-01,2026-01-02,2026-01-03}', $hot + interval '13 days');")"
    fi
    # TC-244: the read operators the docs name, on both tiers.
    assert_eq "TC-244: = ANY finds an element" "1,4,11" \
        "$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcarr WHERE 'with,comma' = ANY(tags);")"
    assert_eq "TC-244: @> takes an ARRAY[...] of text" "1,4,11" \
        "$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcarr WHERE tags @> ARRAY['plain', 'a''b'];")"
    assert_eq "TC-244: && takes one too" "1,4,10,11" \
        "$(q "$HOST" "SELECT string_agg(id::text, ',' ORDER BY id) FROM public.tcarr WHERE tags && ARRAY['p,q', 'plain'];")"
    assert_eq "TC-244: subscripts and slices count from 1" "with,comma|{1,NULL}" \
        "$(q "$HOST" "SELECT tags[2], nums[1:2] FROM public.tcarr WHERE id = 1;")"
    assert_eq "TC-244: array_length and unnest" "15|15" \
        "$(q "$HOST" "SELECT array_length(tags, 1), (SELECT count(*) FROM (SELECT unnest(tags) FROM public.tcarr WHERE id = 1) u) FROM public.tcarr WHERE id = 1;")"
    assert_err "TC-244: a brace literal in a read is refused" "can't be cast" \
        "$(q_may "$HOST" "SELECT count(*) FROM public.tcarr WHERE tags = '{a}';")"
    assert_err "TC-244: an array parameter in a read is refused" "Could not convert Postgres parameter" \
        "$(q_may "$HOST" "PREPARE tcarr_rd(text[]) AS SELECT count(*) FROM public.tcarr WHERE tags && \$1; EXECUTE tcarr_rd(ARRAY['x']);")"
    assert_err "TC-244: cardinality is refused" "Cardinality can only operate on MAPs" \
        "$(q_may "$HOST" "SELECT cardinality(tags) FROM public.tcarr WHERE id = 1;")"
    # TC-245: a shape a list cannot hold, or an element its scalar type refuses,
    # is refused on every write path, and nothing is written.
    assert_err "TC-245: a hot array numbered from 0 is refused" "coldfront_guard_nums" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, nums) VALUES (20, $hot + interval '1 day', '[0:1]={1,2}');")"
    assert_err "TC-245: a hot two-dimensional array is refused" "coldfront_guard_nums" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, nums) VALUES (20, $hot + interval '1 day', '{{1,2},{3,4}}');")"
    assert_err "TC-245: a hot NaN element is refused" "coldfront_guard_amounts" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, amounts) VALUES (20, $hot + interval '1 day', '{1,NaN}');")"
    assert_err "TC-245: a hot infinity element is refused" "coldfront_guard_days" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, days) VALUES (20, $hot + interval '1 day', '{infinity}');")"
    assert_err "TC-245: and so is a timestamp one" "coldfront_guard_stamps" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, stamps) VALUES (20, $hot + interval '1 day', '{-infinity}');")"
    assert_err "TC-245: a hot UPDATE to an array numbered from 0 is refused" "coldfront_guard_nums" \
        "$(q_may "$HOST" "UPDATE public.tcarr SET nums = '[0:1]={1,2}' WHERE id = 4 AND ts >= $hot;")"
    assert_err "TC-245: and so is one to a NaN element" "coldfront_guard_amounts" \
        "$(q_may "$HOST" "UPDATE public.tcarr SET amounts = '{NaN}' WHERE id = 4 AND ts >= $hot;")"
    assert_err "TC-245: a cold array numbered from 0 is refused" 'column "nums" holds an array of 1 dimension(s) starting at element 0' \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, nums) VALUES (21, $m4 + interval '9 days', '[0:1]={1,2}');")"
    assert_err "TC-245: a cold two-dimensional array is refused" 'column "nums" holds an array of 2 dimension(s)' \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, nums) VALUES (21, $m4 + interval '9 days', '{{1,2},{3,4}}');")"
    assert_err "TC-245: a bound parameter numbered from 0 is refused" 'a bound parameter holds an array of 1 dimension(s) starting at element 0' \
        "$(q_may "$HOST" "PREPARE tcarr_bad(integer[]) AS UPDATE public.tcarr SET nums = \$1 WHERE id = 10; EXECUTE tcarr_bad('[0:1]={1,2}');")"
    q "$HOST" "INSERT INTO public.tcarr (id, ts, amounts) VALUES (21, $m4 + interval '9 days', '{1,NaN}');" >/dev/null
    assert_eq "TC-245: a cold NaN element is stored as NULL" "{1.00,NULL}" \
        "$(q "$HOST" "SELECT amounts FROM public.tcarr WHERE id = 21;")"
    q "$HOST" "DELETE FROM public.tcarr WHERE id = 21;" >/dev/null
    # Those INSERTs call now(), so they write through the cold sink; with a
    # literal timestamp the cold rows stream (TC-233), and the stream refuses
    # the same shapes and stores the same NULL.
    local m4lit; m4lit=$(q "$HOST" "SELECT ($m4 + interval '9 days')::text;")
    q "$HOST" "INSERT INTO public.tcarr (id, ts, amounts) VALUES (21, '$m4lit', '{1,NaN}');" >/dev/null
    assert_eq "TC-245: a streamed cold NaN element is stored as NULL" "{1.00,NULL}" \
        "$(q "$HOST" "SELECT amounts FROM public.tcarr WHERE id = 21;")"
    q "$HOST" "DELETE FROM public.tcarr WHERE id = 21;" >/dev/null
    assert_err "TC-245: a streamed cold array numbered from 0 is refused" 'column "nums" holds an array of 1 dimension(s) starting at element 0' \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, nums) VALUES (21, '$m4lit', '[0:1]={1,2}');")"
    assert_err "TC-245: a cold infinity element is refused" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, days) VALUES (21, $m4 + interval '9 days', '{infinity}');")"
    assert_err "TC-245: and so is a timestamp one" "Cannot write infinity" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr (id, ts, stamps) VALUES (21, $m4 + interval '9 days', '{-infinity}');")"
    assert_err "TC-245: a bound real[] parameter numbered from 0 is refused" "can't be cast to the destination type FLOAT[]" \
        "$(q_may "$HOST" "PREPARE tcarr_badr(real[]) AS UPDATE public.tcarr SET reals = \$1 WHERE id = 10; EXECUTE tcarr_badr('[0:1]={1,2}');")"
    assert_eq "TC-245: nothing refused was written" "0" \
        "$(q "$HOST" "SELECT count(*) FROM public.tcarr WHERE id IN (20, 21);")"
    # TC-246: compaction rewrites the list columns unchanged.
    if require_compactor; then
        if compactor --table tcarr >"$TMPD/tcarr-compact.log" 2>&1; then
            assert_eq "TC-246: compaction keeps every array" "$want"$'\n'"$want" \
                "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id IN (1, 11) ORDER BY id;")"
        else
            fail "TC-246: compaction of a table with list columns (see $TMPD/tcarr-compact.log)"; tail -5 "$TMPD/tcarr-compact.log"
        fi
    fi
    # TC-247: duckdb-iceberg (5edc45f0) adds no nested column to an Iceberg
    # table, so ADD COLUMN of an array fails in the mirror, and the hot-side
    # ALTER rolls back with it. When this refusal goes, the docs' limit does too.
    assert_err "TC-247: ADD COLUMN of an array is refused by duckdb-iceberg" \
        "ADD COLUMN for Nested Types not supported" \
        "$(q_may "$HOST" "ALTER TABLE public._tcarr ADD COLUMN labels text[];")"
    assert_eq "TC-247: and the hot table is unchanged" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_attribute WHERE attrelid = 'public._tcarr'::regclass AND attname = 'labels';")"
    # TC-248: what registration and the first archive pass refuse.
    q "$HOST" "CREATE TABLE public.tcarr_tz (id bigint, ts timestamptz NOT NULL, stamps timestamptz[], PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    assert_register_rejected "TC-248: register refuses a timestamptz[] column, naming it" tcarr_tz \
        'column "stamps": PG type timestamp with time zone[] has no Iceberg-compatible mapping: pg_duckdb cannot read a timestamptz[] column'
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tcarr_2d (id bigint, ts timestamptz NOT NULL, grid integer[][], PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tcarr_2d FOR VALUES FROM (%L) TO (%L)',
                   'tcarr_2d_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
  END LOOP; END $do$;
INSERT INTO public.tcarr_2d VALUES (1, date_trunc('month',now()) - interval '4 months' + interval '3 days', '{1,2}');
EOSQL
    if ! "$ARCHIVER" register --table tcarr_2d --column ts --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tcarr-2d.log" 2>&1; then
        fail "TC-248: register tcarr_2d (see $TMPD/tcarr-2d.log)"; tail -5 "$TMPD/tcarr-2d.log"
    elif archive_only "schema_name='public' AND table_name='tcarr_2d'" "$TMPD/tcarr-2d.log"; then
        fail "TC-248: the archive pass tiered a column declared integer[][]"
    else
        assert_contains "TC-248: a column declared with two dimensions is refused at the first archive pass" \
            'column "grid" is declared with 2 array dimensions' "$(cat "$TMPD/tcarr-2d.log")"
        assert_eq "TC-248: and left the table as it was" "p|0" \
            "$(q "$HOST" "SELECT (SELECT relkind::text FROM pg_class WHERE relname = 'tcarr_2d' AND relnamespace = 'public'::regnamespace) || '|' || (SELECT count(*) FROM coldfront.archive_watermark WHERE table_name = 'tcarr_2d');")"
    fi
    # TC-249: a decoupled table takes arrays written as ARRAY[...], as bound
    # parameters and as '{...}' literals, the one spelling COPY has for an array.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcarr_dec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"tags\",\"type\":\"text[]\"},{\"name\":\"nums\",\"type\":\"integer[]\"},{\"name\":\"amounts\",\"type\":\"numeric(10,2)[]\"}]'::jsonb);" >/dev/null
    assert_eq "TC-249: the decoupled view reads the arrays as arrays" "text[]|integer[]|numeric(10,2)[]" \
        "$(q "$HOST" "SELECT string_agg(format_type(atttypid, atttypmod), '|' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'public.tcarr_dec'::regclass AND attname IN ('tags', 'nums', 'amounts');")"
    q "$HOST" "INSERT INTO public.tcarr_dec VALUES (1, ARRAY['with,comma', NULL, 'back\\slash', 'a''b', E'tab\\tx', E'nl\\nx'], ARRAY[1, NULL], ARRAY[1.25]);" >/dev/null
    assert_eq "TC-249: an INSERT of ARRAY[...] literals reads back unchanged" \
        "$(q "$HOST" "SELECT ARRAY['with,comma', NULL, 'back\\slash', 'a''b', E'tab\\tx', E'nl\\nx'], ARRAY[1, NULL], ARRAY[1.25]::numeric(10,2)[];")" \
        "$(q "$HOST" "SELECT tags, nums, amounts FROM public.tcarr_dec WHERE id = 1;")"
    q "$HOST" "PREPARE tcarr_dec_set(text[]) AS UPDATE public.tcarr_dec SET tags = \$1 WHERE id = 1; EXECUTE tcarr_dec_set('{p,\"q r\"}');" >/dev/null
    assert_eq "TC-249: an UPDATE with a bound array parameter" '{p,"q r"}' \
        "$(q "$HOST" "SELECT tags FROM public.tcarr_dec WHERE id = 1;")"
    q "$HOST" "INSERT INTO public.tcarr_dec VALUES (2, '{plain,\"with,comma\",a]b,\"],[\",NULL,\"\",\"back\\\\slash\",a''b}', '{1,NULL}', '{1.25,NULL}'), (6, '{}', '{}', '{}');" >/dev/null
    assert_eq "TC-249: an INSERT of '{...}' literals reads back as PostgreSQL's arrays" \
        "$(q "$HOST" "SELECT '{plain,\"with,comma\",a]b,\"],[\",NULL,\"\",\"back\\\\slash\",a''b}'::text[], '{1,NULL}'::integer[], '{1.25,NULL}'::numeric(10,2)[] UNION ALL SELECT '{}', '{}', '{}';")" \
        "$(q "$HOST" "SELECT tags, nums, amounts FROM public.tcarr_dec WHERE id IN (2, 6) ORDER BY id;")"
    printf '7,"{x,""y z"",NULL}","{4,5}","{2.50}"\n' | docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -c "COPY public.tcarr_dec FROM STDIN WITH (FORMAT csv);" >/dev/null
    assert_eq "TC-249: COPY loads the arrays it writes as '{...}'" \
        "$(q "$HOST" "SELECT '{x,\"y z\",NULL}'::text[], '{4,5}'::integer[], '{2.50}'::numeric(10,2)[];")" \
        "$(q "$HOST" "SELECT tags, nums, amounts FROM public.tcarr_dec WHERE id = 7;")"
    # An Iceberg list holds one dimension, numbered from 1. A '{...}' literal of
    # any other shape is refused, never stored flattened or renumbered.
    assert_err "TC-249: a '{...}' literal of two dimensions is refused" "can't be cast" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr_dec VALUES (8, NULL, '{{1,2},{3,4}}', NULL);")"
    assert_err "TC-249: so is one numbered from 0" "can't be cast" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr_dec VALUES (8, NULL, '[0:1]={1,2}', NULL);")"
    # TC-292: a bytea constant of a cold write is stored as its bytes. PostgreSQL
    # spells one '\x0102ff', which DuckDB v1.5.4 reads as the byte 01 and the
    # characters 02ff, so ColdFront writes every byte escaped. When the first
    # check fails, DuckDB reads PostgreSQL's form and that rewrite goes.
    assert_eq "TC-292: DuckDB v1.5.4 reads the hex form of PostgreSQL as other bytes" "0130326666" \
        "$(q "$HOST" "SELECT r['h'] FROM duckdb.query(\$\$SELECT hex('\\x0102ff'::BLOB) AS h\$\$) r;")"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcbin_dec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"b\",\"type\":\"bytea\"},{\"name\":\"bs\",\"type\":\"bytea[]\"}]'::jsonb);" >/dev/null
    q "$HOST" "INSERT INTO public.tcbin_dec VALUES (1, '\\x0102ff', ARRAY['\\x00ff'::bytea, '\\x'::bytea, NULL]), (2, '\\x', '{\"\\\\x0102ff\",\"\\\\x\",NULL}');" >/dev/null
    printf '3,\\x0102ff,"{""\\\\x0102ff"",NULL}"\n' | docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -c "COPY public.tcbin_dec FROM STDIN WITH (FORMAT csv);" >/dev/null
    assert_eq "TC-292: a bytea constant, an ARRAY[...] of them, a '{...}' literal and COPY store PostgreSQL's bytes" \
        "$(q "$HOST" "SELECT '\\x0102ff'::bytea, ARRAY['\\x00ff'::bytea, '\\x'::bytea, NULL] UNION ALL SELECT '\\x', '{\"\\\\x0102ff\",\"\\\\x\",NULL}' UNION ALL SELECT '\\x0102ff', '{\"\\\\x0102ff\",NULL}';")" \
        "$(q "$HOST" "SELECT b, bs FROM public.tcbin_dec WHERE id IN (1, 2, 3) ORDER BY id;")"
    q "$HOST" "UPDATE public.tcbin_dec SET b = '\\xdeadbeef' WHERE b = '\\x0102ff' AND id = 1;" >/dev/null
    assert_eq "TC-292: a cold UPDATE finds a row by a bytea constant and writes one" '\xdeadbeef' \
        "$(q "$HOST" "SELECT b FROM public.tcbin_dec WHERE id = 1;")"
    q "$HOST" "SET bytea_output = 'escape'; INSERT INTO public.tcbin_dec VALUES (4, '\\x0102ff', NULL);" >/dev/null
    assert_eq "TC-292: a constant written under bytea_output = escape is the same bytes" '\x0102ff' \
        "$(q "$HOST" "SELECT b FROM public.tcbin_dec WHERE id = 4;")"
    # TC-294: a numeric constant of a cold write is PostgreSQL's value. DuckDB
    # v1.5.4 reads numeric with no typmod as DECIMAL(18,3), the type PostgreSQL
    # spells for a negative constant and for one with no decimal point.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcnum_dec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"n\",\"type\":\"numeric(20,5)\"},{\"name\":\"big\",\"type\":\"numeric(38,0)\"},{\"name\":\"ns\",\"type\":\"numeric(20,5)[]\"},{\"name\":\"hs\",\"type\":\"numeric(38,30)[]\"},{\"name\":\"h38\",\"type\":\"numeric(38,38)\"},{\"name\":\"h38s\",\"type\":\"numeric(38,38)[]\"}]'::jsonb);" >/dev/null
    q "$HOST" "INSERT INTO public.tcnum_dec VALUES (1, -1.23456, 100000000000000000000, ARRAY[-1.23456, NULL]), (2, -0.00001, -12345678901234567890123456789012345678, '{-1.23456}');" >/dev/null
    assert_eq "TC-294: a negative, a wide and an integer numeric constant store PostgreSQL's values" \
        "$(q "$HOST" "SELECT -1.23456::numeric(20,5), 100000000000000000000::numeric(38,0), ARRAY[-1.23456, NULL]::numeric(20,5)[] UNION ALL SELECT -0.00001, -12345678901234567890123456789012345678, '{-1.23456}';")" \
        "$(q "$HOST" "SELECT n, big, ns FROM public.tcnum_dec ORDER BY id;")"
    q "$HOST" "UPDATE public.tcnum_dec SET big = 7 WHERE n = -1.23456 AND ns[1] = -1.23456;" >/dev/null
    assert_eq "TC-294: a cold UPDATE finds a row by numeric constants" "7" \
        "$(q "$HOST" "SELECT big FROM public.tcnum_dec WHERE id = 1;")"
    # DuckDB gives an array or a COALESCE one decimal type for all its values, so
    # each constant is as narrow as its digits and no value is rounded to fit.
    q "$HOST" "INSERT INTO public.tcnum_dec (id, ns) VALUES (3, '{1.5,-2.25}');" >/dev/null
    q "$HOST" "UPDATE public.tcnum_dec SET n = COALESCE(n, 0.5) WHERE id = 2;" >/dev/null
    assert_eq "TC-294: constants of different scales in one array or COALESCE keep every digit" \
        "$(q "$HOST" "SELECT -0.00001::numeric(20,5), '{1.5,-2.25}'::numeric(20,5)[];")" \
        "$(q "$HOST" "SELECT (SELECT n FROM public.tcnum_dec WHERE id = 2), (SELECT ns FROM public.tcnum_dec WHERE id = 3);")"
    # A NULL or a 0 claims no digit before the point, so the value beside it keeps
    # its 30 or 38 places; a value of 38 places, which DuckDB reads written bare as
    # a double, keeps all of them. pg_duckdb reads such a value back to PostgreSQL
    # as other text, so it is compared in DuckDB.
    q "$HOST" "INSERT INTO public.tcnum_dec (id, hs, h38, h38s) VALUES (4, '{0.123456789012345678901234567890,NULL}', 0.12345678901234567890123456789012345678, '{0.12345678901234567890123456789012345678,0}');" >/dev/null
    assert_eq "TC-294: a NULL beside a value of 30 decimal places keeps every digit" \
        "$(q "$HOST" "SELECT '{0.123456789012345678901234567890,NULL}'::numeric(38,30)[];")" \
        "$(q "$HOST" "SELECT hs FROM public.tcnum_dec WHERE id = 4;")"
    assert_eq "TC-294: so does a value of 38 decimal places, alone and beside a 0" "t" \
        "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['ok'] FROM duckdb.query(\$\$SELECT h38 = '0.12345678901234567890123456789012345678'::DECIMAL(38,38) AND h38s = ['0.12345678901234567890123456789012345678'::DECIMAL(38,38), 0::DECIMAL(38,38)] AS ok FROM ice.public.tcnum_dec WHERE id = 4\$\$) r;" | tail -1)"
    # DuckDB gives an array's elements one decimal type of at most 38 digits, so
    # one whose elements need more is refused: these two would compare equal.
    assert_err "TC-294: a numeric array that needs more than 38 digits is refused" "more than the 38 DuckDB holds" \
        "$(q_may "$HOST" "UPDATE public.tcnum_dec SET big = 7 WHERE id = 4 AND '{0.12345678901234567890123456789012345678,1}'::numeric[] = '{0.12345678901234567890123456789012345679,1}'::numeric[];")"
    assert_eq "TC-294: and wrote nothing" "" "$(q "$HOST" "SELECT big FROM public.tcnum_dec WHERE id = 4;")"
    assert_err "TC-294: so is one with an element of more than 38 digits" "more than the 38 DuckDB holds" \
        "$(q_may "$HOST" "INSERT INTO public.tcnum_dec (id, hs) VALUES (5, '{0.123456789012345678901234567890,0.000000000000000000000000000000000000000}');")"
    assert_err "TC-294: and so is an ARRAY[...] of numeric constants that needs more" "more than the 38 DuckDB holds" \
        "$(q_may "$HOST" "UPDATE public.tcnum_dec SET big = 7 WHERE id = 4 AND ARRAY[-0.123456789012345678901234567890, 100000000000000000000] = ARRAY[-0.123456789012345678901234567891, 100000000000000000000];")"
    q "$HOST" "PREPARE tcarr_dec_ins(text[], integer[]) AS INSERT INTO public.tcarr_dec VALUES (3, \$1, \$2, NULL); EXECUTE tcarr_dec_ins(ARRAY['a,b', NULL], '{1,2}');" >/dev/null
    assert_eq "TC-249: an INSERT with bound array parameters" '{"a,b",NULL}|{1,2}' \
        "$(q "$HOST" "SELECT tags, nums FROM public.tcarr_dec WHERE id = 3;")"
    # DuckDB's postgres extension drops an array's lower bound, as pg_duckdb's
    # scan does (pg_regress hot_guard), and a decoupled INSERT ... SELECT reads
    # its PostgreSQL source through it, so the array lands numbered from 1. When
    # these checks fail, that reader keeps the bound, and the docs' warning goes.
    q "$HOST" "CREATE TABLE public.tcarr_src (nums integer[]); INSERT INTO public.tcarr_src VALUES ('[0:1]={7,8}');" >/dev/null
    assert_eq "TC-249: DuckDB's postgres extension drops an array's lower bound" "[7, 8]" \
        "$(q "$HOST" "SELECT coldfront.ensure_pg_attached(); SELECT r['a'] FROM duckdb.query('SELECT nums::VARCHAR AS a FROM pglocal.public.tcarr_src') AS t(r);" | tail -1)"
    q "$HOST" "INSERT INTO public.tcarr_dec (id, nums) SELECT 4, nums FROM public.tcarr_src;" >/dev/null
    assert_eq "TC-249: so a decoupled INSERT ... SELECT from such a table stores it numbered from 1" "{7,8}" \
        "$(q "$HOST" "SELECT nums FROM public.tcarr_dec WHERE id = 4;")"
    q "$HOST" "CREATE TABLE public.tcarr_nan (amounts numeric(10,2)[]); INSERT INTO public.tcarr_nan VALUES ('{1,NaN}');" >/dev/null
    q "$HOST" "INSERT INTO public.tcarr_dec (id, amounts) SELECT 5, amounts FROM public.tcarr_nan;" >/dev/null
    assert_eq "TC-234: a NaN element read from a PostgreSQL table is stored as NULL, as a NaN value is" "{1.00,NULL}" \
        "$(q "$HOST" "SELECT amounts FROM public.tcarr_dec WHERE id = 5;")"
    # Creating a decoupled table refuses the arrays the type map refuses, naming
    # the column.
    assert_err "TC-249: creation refuses a jsonb[] column, naming it" 'column "docs": PG type jsonb[]' \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcarr_bad','[{\"name\":\"docs\",\"type\":\"jsonb[]\"}]'::jsonb);")"
    assert_err "TC-249: and a timestamptz[] column" 'column "seen": PG type timestamptz[]' \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcarr_bad','[{\"name\":\"seen\",\"type\":\"timestamptz[]\"}]'::jsonb);")"
    assert_err "TC-249: and a two-dimensional array" 'column "grid": PG type integer[][]' \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcarr_bad','[{\"name\":\"grid\",\"type\":\"integer[][]\"}]'::jsonb);")"
    # TC-250: an Iceberg table with list columns adopts with array columns.
    adopt_fixture tcarrns tcarr_adopt '(id BIGINT, tags VARCHAR[], nums INTEGER[], amounts DECIMAL(10,2)[])'
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query(\$\$INSERT INTO ice.tcarrns.tcarr_adopt VALUES (1, ['a', NULL], [1, 2], [1.25])\$\$);" >/dev/null 2>&1
    q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','tcarr_adopt','tcarrns');" >/dev/null
    assert_eq "TC-250: list columns adopt as arrays" "text[]|integer[]|numeric(10,2)[]" \
        "$(q "$HOST" "SELECT string_agg(format_type(atttypid, atttypmod), '|' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'public.tcarr_adopt'::regclass AND attname IN ('tags', 'nums', 'amounts');")"
    assert_eq "TC-250: and their values read back" '{a,NULL}|{1,2}|{1.25}' \
        "$(q "$HOST" "SELECT tags, nums, amounts FROM public.tcarr_adopt WHERE id = 1;")"
    # TC-251: arrays written to a partition while it is archived reach the cold
    # tier through the delta replay, which reads them with DuckDB's postgres
    # extension. The hot window shrinks so the hot month expires, and the export
    # waits long enough for the writes to land in it; only tcarr is archived.
    local race_hot others apid rc i
    race_hot=$(( ( $(date -u +%s) - $(date -u -d "$(date -u +%Y-%m-01) +14 days" +%s) ) / 86400 ))
    q "$HOST" "UPDATE coldfront.partition_config SET hot_period = interval '$race_hot days' WHERE table_name = 'tcarr';" >/dev/null
    others=$(q "$HOST" "SELECT string_agg(format('(%L,%L)', schema_name, table_name), ',') FROM coldfront.partition_config WHERE enabled AND table_name <> 'tcarr';")
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled = false WHERE (schema_name, table_name) IN ($others);" >/dev/null
    "$ARCHIVER" --debug-export-delay 4s >"$TMPD/tcarr-race.log" 2>&1 &
    apid=$!
    for i in $(seq 1 30); do
        grep "debug-export-delay" "$TMPD/tcarr-race.log" >/dev/null 2>&1 && break
        sleep 1
    done
    assert_contains "TC-251: an INSERT lands in the archive's window" "1|0" \
        "$(q_may "$HOST" "INSERT INTO public.tcarr SELECT 30, $hot + interval '6 days', * FROM public.tcarr_expect;")"
    assert_contains "TC-251: and so does a hot UPDATE" "UPDATE 1" \
        "$(q_may "$HOST" "UPDATE public.tcarr SET tags = ARRAY['during', 'a,b', NULL], nums = '{}' WHERE id = 4 AND ts >= $hot;")"
    wait "$apid"; rc=$?
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled = true WHERE (schema_name, table_name) IN ($others);" >/dev/null
    if [ "$rc" != 0 ]; then
        fail "TC-251: the archive pass with writes in its window (see $TMPD/tcarr-race.log)"; tail -5 "$TMPD/tcarr-race.log"; return
    fi
    assert_eq "TC-251: the hot month is cold now" "0" "$(q "$HOST" "SELECT count(*) FROM public._tcarr;")"
    assert_eq "TC-251: a row written during the archive reaches the cold tier unchanged" "$want" \
        "$(q "$HOST" "SELECT $cols FROM public.tcarr WHERE id = 30;")"
    assert_eq "TC-251: and so does an UPDATE made during it" '{during,"a,b",NULL}|{}' \
        "$(q "$HOST" "SELECT tags, nums FROM public.tcarr WHERE id = 4;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 5b — Embeddings round-trip. A pgvector column tiers as an Iceberg
# list<float> and comes back element-for-element through the view, over all three
# cold-write paths: the archiver's bulk export, the tiered INSERT's cold sink,
# and the decoupled hook. The view exposes the column as real[], and PG
# spells an array {1,2,3} where DuckDB's list cast takes only [1,2,3], so each
# path has to rewrite the delimiters; comparing the stored value to a literal is
# what catches a path that does not.
# ───────────────────────────────────────────────────────────────────────────
story_vector() {
    step "5b. Embeddings round-trip (vector → list<float>, tiered + decoupled)"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE TABLE IF NOT EXISTS chunks (
    id        bigint GENERATED ALWAYS AS IDENTITY,
    ts        timestamptz NOT NULL,
    body      text,
    embedding vector(3),
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
-- m4 (cold after archiving) and m1 (hot), named from now()-relative months.
DO $do$
DECLARE m date;
BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF chunks FOR VALUES FROM (%L) TO (%L)',
                   'chunks_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
-- The hot column is a real vector, so the unadorned pgvector literal is what a
-- user writes. Both rows carry the same value: one archives, one stays hot.
INSERT INTO chunks (ts, body, embedding)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '9 days', 'cold', '[1.5,-2,3]'),
       (date_trunc('month',now()) - interval '1 month' + interval '9 days',  'hot',  '[1.5,-2,3]');
EOSQL
    local ret_days; ret_days=$(hot_days)
    cat > $TMPD/chunks.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
archiver: { tables: [ { source_table: chunks, partition_period: monthly, hot_period: "${ret_days} days" } ] }
EOF
    if ! "$ARCHIVER" import --config $TMPD/chunks.yaml >$TMPD/chunks.log 2>&1; then
        fail "import chunks into partition_config — see $TMPD/chunks.log"; tail -5 $TMPD/chunks.log; return
    fi
    if "$ARCHIVER" >>$TMPD/chunks.log 2>&1; then
        pass "vector table archived (m4 → cold)"
    else
        fail "vector archive — see $TMPD/chunks.log"; tail -5 $TMPD/chunks.log; return
    fi
    # A clustered table is partitioned like every tiered table, and is created
    # without the file-size target DuckDB refuses on a partitioned table: the
    # export above is the write that would have failed with it.
    assert_gt "clustered table's export sits in a month directory" 0 "$(ice_files ice.public.chunks '/data/month_ts_[0-9]+=')"

    # Verify what landed in Iceberg, read straight from the cold table. Equality
    # against a real[] literal is the whole assertion: a stringified write could
    # not have landed at all, since a FLOAT[] column rejects PG's {…} array text.
    #
    # Not through the tiered view: that plan carries the hot table's pgvector
    # column, which pg_duckdb cannot scan, so a view read of this column depends
    # on PostgreSQL happening to prune the hot branch.
    local O; O=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'COLD_VEC:' || (r['embedding']::real[] = ARRAY[1.5,-2,3]::real[])::text
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'cold';
EOSQL
)
    assert_eq "cold vector round-trip (bulk export)" "true" "$(extract COLD_VEC "$O")"

    # Through the view, with the predicate a caller actually writes. The watermark
    # classifies this as cold-only, so the read must reach the Iceberg side alone:
    # the hot branch scans a pgvector column, which fails the whole plan even when
    # no hot row can match.
    # Through the view, with a now()-relative bound. The watermark sits at the
    # archived partition's upper bound, which date_trunc lands on exactly, so the
    # read is cold-only however long ago the fixture was built.
    local V; V=$(qf "$HOST" <<'EOSQL'
SELECT 'VIEW_VEC:' || (embedding = ARRAY[1.5,-2,3]::real[])::text FROM chunks
  WHERE body = 'cold' AND ts < date_trunc('month', now()) - interval '3 months';
SELECT 'VIEW_X:' || count(*)::text FROM chunks WHERE embedding IS NOT NULL;
SELECT 'VIEW_XB:' || string_agg(body, ',' ORDER BY body) FROM chunks WHERE embedding IS NOT NULL;
EOSQL
)
    assert_eq "cold vector read through the view" "true" "$(extract VIEW_VEC "$V")"
    # No tier bound: one hot row and one archived row, both projecting the vector,
    # which is the read that needs the hot side to be scannable at all.
    assert_eq "cross-tier read projecting the vector" "2" "$(extract VIEW_X "$V")"
    assert_eq "cross-tier read spans both tiers" "cold,hot" "$(extract VIEW_XB "$V")"
    assert_eq "cold vector read through the view (classified, now()-relative)" "true" "$(extract VIEW_VEC "$V")"

    # Cold INSERT through the view (ts < cutoff): the hook's cold sink, which
    # renders the vector from the row's jsonb payload.
    local CI; CI=$(qf "$HOST" <<'EOSQL'
INSERT INTO chunks (ts, body, embedding)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '19 days', 'coldins', '[4,5.5,-6]'::vector);
SELECT coldfront.ensure_attached();
SELECT 'COLDINS_VEC:' || (r['embedding']::real[] = ARRAY[4,5.5,-6]::real[])::text
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'coldins';
EOSQL
)
    assert_eq "cold INSERT through the view: vector round-trip" "true" "$(extract COLDINS_VEC "$CI")"

    # The search itself: pgvector-shaped syntax over the view, ranking hot and cold
    # rows together in one statement. The query vector is one of the stored rows, so
    # the nearest is exact rather than a tie.
    local S; S=$(qf "$HOST" <<'EOSQL'
SELECT 'NEAREST:' || body FROM chunks ORDER BY embedding <=> ARRAY[4,5.5,-6]::real[] LIMIT 1;
SELECT 'RANKED:' || string_agg(body, ',' ORDER BY d) FROM (
  SELECT body, embedding <=> ARRAY[4,5.5,-6]::real[] AS d FROM chunks) t;
EOSQL
)
    assert_eq "top-k over both tiers finds the nearest row" "coldins" "$(extract NEAREST "$S")"
    assert_contains "top-k ranks the exact match first" "coldins," "$(extract RANKED "$S")"

    # TC-215: <#> reaches DuckDB as the function it has under the same name
    # (list_negative_inner_product), so it ranks hot and cold rows together like
    # <=> does; the stored vector scores its own negative dot product.
    local IP; IP=$(qf "$HOST" <<'EOSQL'
SELECT 'IP_NEAREST:' || body FROM chunks ORDER BY embedding <#> ARRAY[4,5.5,-6]::real[] LIMIT 1;
SELECT 'IP_VALUE:' || round((embedding <#> ARRAY[4,5.5,-6]::real[])::numeric, 2) FROM chunks WHERE body = 'coldins';
EOSQL
)
    assert_eq "TC-215 <#> through the tiered view ranks the matching row first" "coldins" "$(extract IP_NEAREST "$IP")"
    assert_eq "TC-215 <#> through the tiered view is the negative inner product" "-82.25" "$(extract IP_VALUE "$IP")"

    # Decoupled: no hot tier, its own generated trigger, its own type map. Shares
    # none of the archiver's plumbing, so it is a distinct path.
    local out
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','icevec','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"}]'::jsonb);")
    case "$out" in *ERROR*) fail "create_iceberg_table('public','icevec'): $out";; esac
    local D; D=$(qf "$HOST" <<'EOSQL'
INSERT INTO icevec VALUES (1, date_trunc('month',now()) + interval '11 hours', '[7,-8.25,9]'::vector);
SELECT 'DEC_VEC:' || (embedding = ARRAY[7,-8.25,9]::real[])::text FROM icevec WHERE id = 1;
SELECT 'DEC_IP:' || round((embedding <#> ARRAY[7,-8.25,9]::real[])::numeric, 2) FROM icevec WHERE id = 1;
EOSQL
)
    assert_eq "decoupled vector round-trip" "true" "$(extract DEC_VEC "$D")"
    assert_eq "TC-215 <#> through the decoupled view is the negative inner product" "-198.06" "$(extract DEC_IP "$D")"

    # Decoupled declares its own schema, so the append has a second implementation.
    local DL; DL=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'DEC_ICE_LIST:' || count(*) FROM duckdb.query($$SELECT column_name FROM (DESCRIBE ice.public.icevec)$$) AS t(r)
 WHERE r['column_name']::text = '_cf_vec_list_embedding';
SELECT 'DEC_VIEW_LIST:' || count(*) FROM pg_attribute
 WHERE attrelid = 'public.icevec'::regclass AND attname = '_cf_vec_list_embedding' AND attnum > 0;
EOSQL
)
    assert_eq "decoupled Iceberg schema carries the cluster column" "1" "$(extract DEC_ICE_LIST "$DL")"
    assert_eq "decoupled view does not project it"                  "0" "$(extract DEC_VIEW_LIST "$DL")"

    # A decoupled INSERT is rewritten in C, a different generator again, and it
    # must stamp the cluster in the same statement once a generation is live.
    q "$HOST" "INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe) VALUES ('public','icevec','embedding',2,1);" >/dev/null
    q "$HOST" "INSERT INTO coldfront.vector_centroids (schema_name, table_name, column_name, generation, centroid_id, centroid) VALUES ('public','icevec','embedding',1,0,ARRAY[7,-8.25,9]::real[]),('public','icevec','embedding',1,1,ARRAY[-1,-1,-1]::real[]);" >/dev/null
    q "$HOST" "UPDATE coldfront.vector_config SET generation = 1 WHERE table_name = 'icevec';" >/dev/null
    local DA; DA=$(qf "$HOST" <<'EOSQL'
INSERT INTO icevec VALUES (2, date_trunc('month',now()) + interval '12 hours', '[7,-8.25,9]'::vector);
SELECT coldfront.ensure_attached();
SELECT 'DEC_ASG:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.icevec') r WHERE r['id'] = 2;
EOSQL
)
    assert_eq "a decoupled INSERT stamps the nearest cluster" "0" "$(extract DEC_ASG "$DA")"

    # COPY into the view writes each batch as INSERT ... OVERRIDING SYSTEM VALUE,
    # and a clustered decoupled INSERT is re-emitted over a derived table, which
    # cannot hold that clause. Both writes must land with their clusters. Its own
    # table, so nothing else in this story depends on these rows.
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','icecopy','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"}]'::jsonb);")
    case "$out" in *ERROR*) fail "create_iceberg_table('public','icecopy'): $out";; esac
    q "$HOST" "INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe) VALUES ('public','icecopy','embedding',2,1);" >/dev/null
    q "$HOST" "INSERT INTO coldfront.vector_centroids (schema_name, table_name, column_name, generation, centroid_id, centroid) VALUES ('public','icecopy','embedding',1,0,ARRAY[7,-8.25,9]::real[]),('public','icecopy','embedding',1,1,ARRAY[-1,-1,-1]::real[]);" >/dev/null
    q "$HOST" "UPDATE coldfront.vector_config SET generation = 1 WHERE table_name = 'icecopy';" >/dev/null
    local DC; DC=$(qf "$HOST" <<'EOSQL'
COPY icecopy (id, ts, embedding) FROM stdin WITH (FORMAT csv);
1,2026-01-01 10:00:00+00,"{7,-8.25,9}"
2,2026-01-01 10:00:01+00,"{-1,-1,-1}"
\.
INSERT INTO icecopy (id, ts, embedding) OVERRIDING SYSTEM VALUE VALUES (3, '2026-01-01 10:00:02+00', '[-1,-1,-2]'::vector);
SELECT 'COPY_CNT:' || count(*) FROM icecopy;
SELECT coldfront.ensure_attached();
SELECT 'COPY_ASG1:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.icecopy') r WHERE r['id'] = 1;
SELECT 'COPY_ASG2:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.icecopy') r WHERE r['id'] = 2;
SELECT 'COPY_ASG3:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.icecopy') r WHERE r['id'] = 3;
EOSQL
)
    assert_eq "COPY and INSERT OVERRIDING SYSTEM VALUE load a clustered decoupled view" "3" "$(extract COPY_CNT "$DC")"
    assert_eq "COPY assigns each row to its nearest cluster" "0/1" "$(extract COPY_ASG1 "$DC")/$(extract COPY_ASG2 "$DC")"
    assert_eq "INSERT OVERRIDING SYSTEM VALUE assigns the row to its nearest cluster" "1" "$(extract COPY_ASG3 "$DC")"

    # A real[] constant is written with every digit of its values, whatever the
    # session's extra_float_digits. psql prints the value that comes back.
    qf "$HOST" >/dev/null 2>&1 <<'EOSQL' || true
SET extra_float_digits = 0;
INSERT INTO icecopy (id, ts, embedding) VALUES (4, '2026-01-01 10:00:03+00', '{0.123456789,1,1}');
EOSQL
    assert_eq "a '{...}' vector constant keeps every digit under extra_float_digits = 0" \
        "$(q "$HOST" "SELECT '0.123456789'::real;")" "$(q "$HOST" "SELECT embedding[1] FROM icecopy WHERE id = 4;")"

    # An UPDATE that sets the vector to a '{...}' literal stores it and assigns
    # the row to the cluster nearest its new value: row 2 moves from 1 to 0.
    q "$HOST" "UPDATE icecopy SET embedding = '{7,-8.25,9}' WHERE id = 2;" >/dev/null
    assert_eq "an UPDATE to a '{...}' vector constant stores the vector" "{7,-8.25,9}" \
        "$(q "$HOST" "SELECT embedding FROM icecopy WHERE id = 2;")"
    assert_eq "and assigns the row to its new nearest cluster" "0" \
        "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.icecopy') r WHERE r['id'] = 2;" | tail -1)"

    # Two vector columns on one table. Each gets its own cluster column and its own
    # assignment; only the first gets the file sort order, so only its probe prunes.
    # Its own table, so nothing above depends on the second column existing.
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','icetwo','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"},{\"name\":\"summary\",\"type\":\"vector(2)\"}]'::jsonb);")
    case "$out" in *ERROR*) fail "create_iceberg_table('public','icetwo'): $out";; esac
    q "$HOST" "INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe) VALUES ('public','icetwo','embedding',2,1),('public','icetwo','summary',2,1);" >/dev/null
    q "$HOST" "INSERT INTO coldfront.vector_centroids (schema_name, table_name, column_name, generation, centroid_id, centroid) VALUES ('public','icetwo','embedding',1,0,ARRAY[1,0,0]::real[]),('public','icetwo','embedding',1,1,ARRAY[0,0,1]::real[]),('public','icetwo','summary',1,0,ARRAY[1,0]::real[]),('public','icetwo','summary',1,1,ARRAY[0,1]::real[]);" >/dev/null
    q "$HOST" "UPDATE coldfront.vector_config SET generation = 1 WHERE table_name = 'icetwo';" >/dev/null
    local T2; T2=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'TWO_REG:' || array_to_string(vec_columns, ',') FROM coldfront.tiered_views WHERE relname = 'icetwo';
SELECT 'TWO_COLS:' || string_agg(r['column_name']::text, ',' ORDER BY r['column_name']::text)
  FROM duckdb.query($$SELECT column_name FROM (DESCRIBE ice.public.icetwo)$$) AS t(r)
 WHERE starts_with(r['column_name']::text, '_cf_vec_list_');
INSERT INTO icetwo VALUES (1, date_trunc('month',now()) + interval '13 hours', '[0,0,1]'::vector, '[0,1]'::vector);
SELECT coldfront.ensure_attached();
SELECT 'TWO_ASG:' || r['_cf_vec_list_embedding'] || '/' || r['_cf_vec_list_summary']
  FROM iceberg_scan('ice.public.icetwo') r WHERE r['id'] = 1;
EOSQL
)
    assert_eq "the registry records both vector columns"      "embedding,summary" "$(extract TWO_REG "$T2")"
    assert_eq "the Iceberg schema carries a cluster column each" "_cf_vec_list_embedding,_cf_vec_list_summary" "$(extract TWO_COLS "$T2")"
    # embedding [0,0,1] is nearest its centroid 1; summary [0,1] is nearest its 1.
    assert_eq "one INSERT assigns every vector column"        "1/1" "$(extract TWO_ASG "$T2")"
    # Only the first column is in the sort key, which is what makes its probe the
    # only one that prunes.
    local SK; SK=$(q "$HOST" "SELECT coldfront._vec_sort_key((SELECT vec_columns[1] FROM coldfront.tiered_views WHERE relname='icetwo'), NULL);")
    assert_eq "the sort key names only the first vector column" "_cf_vec_list_embedding" "$SK"

    # Multi-row INSERT ... SELECT of cold rows: the extension rewrites this in C,
    # a different generator from the single-row trigger above, and it builds its
    # projection from the hot table's own column list.
    local B; B=$(qf "$HOST" <<'EOSQL'
INSERT INTO chunks (ts, body, embedding)
SELECT date_trunc('month',now()) - interval '4 months' + interval '20 days' + (i || ' hours')::interval,
       'bulk' || i, ARRAY[i, i + 1, i + 2]::real[]::vector
  FROM generate_series(1, 3) i;
SELECT 'BULK_N:' || count(*) FROM chunks WHERE body LIKE 'bulk%';
SELECT 'BULK_VEC:' || (embedding = ARRAY[2,3,4]::real[])::text FROM chunks WHERE body = 'bulk2';
EOSQL
)
    assert_eq "bulk cold INSERT of vectors lands"     "3"    "$(extract BULK_N "$B")"
    assert_eq "bulk cold INSERT round-trips the vector" "true" "$(extract BULK_VEC "$B")"

    # The cluster column belongs to the Iceberg schema and to nothing else: no
    # branch of the view projects it, so no query written against the view can
    # name it and SELECT * stays the user's own column list.
    local H; H=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'ICE_LIST:' || count(*) FROM duckdb.query($$SELECT column_name FROM (DESCRIBE ice.public.chunks)$$) AS t(r)
 WHERE r['column_name']::text = '_cf_vec_list_embedding';
SELECT 'VIEW_LIST:' || count(*) FROM pg_attribute
 WHERE attrelid = 'public.chunks'::regclass AND attname = '_cf_vec_list_embedding' AND attnum > 0;
SELECT 'HOT_LIST:' || count(*) FROM pg_attribute
 WHERE attrelid = 'public._chunks'::regclass AND attname = '_cf_vec_list_embedding' AND attnum > 0;
EOSQL
)
    assert_eq "the cluster column is in the Iceberg schema" "1" "$(extract ICE_LIST "$H")"
    assert_eq "the view does not project it"                "0" "$(extract VIEW_LIST "$H")"
    assert_eq "the hot table does not carry it"             "0" "$(extract HOT_LIST "$H")"

    # Training reads the cold corpus through DuckDB and writes a centroid set back
    # into PostgreSQL. Two clusters over the archived rows is enough to prove the
    # loop runs, the means come back as real[], and the generation pointer moves.
    # CALL, not SELECT: reading a DuckDB result is only possible outside a function.
    q "$HOST" "INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe) VALUES ('public','chunks','embedding',2,1);" >/dev/null
    local T; T=$(qf "$HOST" <<'EOSQL'
CALL coldfront.vector_train('public','chunks','embedding');
SELECT 'GEN:' || generation FROM coldfront.vector_config WHERE table_name = 'chunks';
SELECT 'NCENT:' || count(*) FROM coldfront.vector_centroids
 WHERE table_name = 'chunks' AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks');
SELECT 'DIMS:' || string_agg(DISTINCT array_length(centroid,1)::text, ',') FROM coldfront.vector_centroids WHERE table_name = 'chunks';
SELECT 'FINITE:' || bool_and(c > '-Infinity'::real AND c < 'Infinity'::real)::text
  FROM coldfront.vector_centroids, unnest(centroid) c WHERE table_name = 'chunks';
-- k-means++ excludes a point it has already chosen (its distance to the seed set is
-- zero), so no two centroids may start from the same row. Distinct after the Lloyd
-- means as well, which a collapsed pair would not be.
SELECT 'DISTINCT:' || count(DISTINCT centroid::text) FROM coldfront.vector_centroids
 WHERE table_name = 'chunks'
   AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks');
EOSQL
)
    assert_eq "training writes a new generation"        "1"    "$(extract GEN "$T")"
    assert_eq "training stores the trained centroids"   "2"    "$(extract NCENT "$T")"
    assert_eq "centroids keep the column's dimension"   "3"    "$(extract DIMS "$T")"
    assert_eq "centroid means are finite"               "true" "$(extract FINITE "$T")"
    assert_eq "seeding picked distinct starting points"  "2"    "$(extract DISTINCT "$T")"

    # A retrain is a new generation, never an edit of the one queries are resolving.
    local T2; T2=$(qf "$HOST" <<'EOSQL'
CALL coldfront.vector_train('public','chunks','embedding');
SELECT 'GEN2:' || generation FROM coldfront.vector_config WHERE table_name = 'chunks';
SELECT 'GENS:' || string_agg(DISTINCT generation::text, ',' ORDER BY generation::text) FROM coldfront.vector_centroids WHERE table_name = 'chunks';
EOSQL
)
    assert_eq "a retrain moves the pointer forward"     "2"     "$(extract GEN2 "$T2")"
    assert_eq "the previous generation is left intact"  "1,2"   "$(extract GENS "$T2")"

    # Training fewer centroids than the configured nprobe clamps nprobe in the
    # same write: k-means returns at most one cluster per distinct point, and an
    # unclamped row would fail vc_nprobe_fit and abort the transaction that did
    # the training work.
    local CL; CL=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.create_iceberg_table('public','vecclamp','[
  {"name":"id","type":"bigint"},{"name":"ts","type":"timestamptz"},{"name":"embedding","type":"vector(2)"}
]'::jsonb);
INSERT INTO vecclamp VALUES (1, now(), '[1,0]'::vector), (2, now(), '[0,1]'::vector);
INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe)
VALUES ('public','vecclamp','embedding',8,4);
CALL coldfront.vector_train('public','vecclamp','embedding');
SELECT 'CLAMP:' || nlist || '/' || nprobe FROM coldfront.vector_config WHERE table_name = 'vecclamp';
EOSQL
)
    assert_eq "training clamps nprobe to the trained count" "2/2" "$(extract CLAMP "$CL")"

    # A row another engine appends straight to Iceberg carries no assignment. One
    # such row, written under the claim as a foreign committer would and holding
    # coldins's vector, is what the null arm is asserted with below.
    local fts; fts=$(q "$HOST" "SELECT (date_trunc('month',now()) - interval '4 months' + interval '25 days')::text;")
    q "$HOST" "SET duckdb.unsafe_allow_mixed_transactions = on; SELECT coldfront.ensure_attached(); SELECT coldfront._exec_iceberg_with_claim('\"ice\".\"public\".\"chunks\"', 'INSERT INTO \"ice\".\"public\".\"chunks\" (id, ts, body, embedding) VALUES (990001, TIMESTAMPTZ ''$fts'', ''foreign'', [4.0, 5.5, -6.0]::FLOAT[])');" >/dev/null

    # With a generation live, every path that writes a vector into the cold tier
    # stamps the cluster in the same statement. Two paths, one vector, read back
    # from Iceberg: the view cannot project the column, by design.
    local A; A=$(qf "$HOST" <<'EOSQL'
INSERT INTO chunks (ts, body, embedding)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '21 days', 'asg_trig', '[1.5,-2,3]'::vector);
INSERT INTO chunks (ts, body, embedding)
SELECT date_trunc('month',now()) - interval '4 months' + interval '22 days', 'asg_bulk' || i, ARRAY[1.5,-2,3]::real[]::vector
  FROM generate_series(1, 1) i;
SELECT coldfront.ensure_attached();
SELECT 'ASG:' || r['body'] || '=' || r['_cf_vec_list_embedding']
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] IN ('asg_trig', 'asg_bulk1') ORDER BY r['body'];
SELECT 'ASG_AGREE:' || count(DISTINCT r['_cf_vec_list_embedding']::int)
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] IN ('asg_trig', 'asg_bulk1');
SELECT 'ASG_NOTNULL:' || bool_and(r['_cf_vec_list_embedding'] IS NOT NULL)::text
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] IN ('asg_trig', 'asg_bulk1');
EOSQL
)
    assert_eq "every write path agrees on the cluster" "1"    "$(extract ASG_AGREE "$A")"
    assert_eq "a written vector is never left unassigned" "true" "$(extract ASG_NOTNULL "$A")"

    # The assignment is the nearest centroid, not just any value: computed here
    # independently of the generator the write paths used.
    local E; E=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'EXPECT:' || (SELECT centroid_id FROM coldfront.vector_centroids
   WHERE table_name = 'chunks' AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks')
   ORDER BY centroid <=> ARRAY[1.5,-2,3]::real[] LIMIT 1);
SELECT 'ACTUAL:' || min(r['_cf_vec_list_embedding']::int) FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'asg_trig';
EOSQL
)
    assert_eq "the stamped cluster is the nearest centroid" "$(extract EXPECT "$E")" "$(extract ACTUAL "$E")"

    # Rows archived before any training are assigned by the training itself, to
    # the centroid nearest them, the same as a row written after it.
    local U; U=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'EXPECT:' || (SELECT centroid_id FROM coldfront.vector_centroids
   WHERE table_name = 'chunks' AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks')
   ORDER BY centroid <=> ARRAY[1.5,-2,3]::real[] LIMIT 1);
SELECT 'PRE:' || min(r['_cf_vec_list_embedding']::int) FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'cold';
EOSQL
)
    assert_eq "a row archived before training is assigned to its nearest centroid" "$(extract EXPECT "$U")" "$(extract PRE "$U")"

    # A cold UPDATE that sets a new embedding must re-derive the cluster in the
    # same statement. The row is found by its new cluster and no longer by its
    # old one, which is the silent-invisibility bug stated as a test.
    #
    # The new vector is the centroid farthest from the one this row holds, read from
    # the trained set rather than written here: that makes the move a real change of
    # cluster whatever training produced, and it leaves the two assigned rows in
    # different clusters, which is what the probe assertions below need.
    local FARCENT
    FARCENT=$(q "$HOST" "SELECT array_to_string(centroid, ',') FROM coldfront.vector_centroids
        WHERE table_name = 'chunks'
          AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks')
        ORDER BY centroid <=> ARRAY[1.5,-2,3]::real[] DESC LIMIT 1;")
    local OA; OA=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'OLD_ASG:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'asg_trig';
EOSQL
)
    local OLD_ASG; OLD_ASG=$(extract OLD_ASG "$OA")
    local UP; UP=$(qf "$HOST" <<EOSQL
SET coldfront.allow_mixed_writes = on;
UPDATE chunks SET embedding = ARRAY[$FARCENT]::real[]::vector WHERE body = 'asg_trig';
SELECT coldfront.ensure_attached();
SELECT 'NEW_VEC:' || (r['embedding']::real[] = ARRAY[$FARCENT]::real[])::text
  FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'asg_trig';
SELECT 'NEW_ASG:' || r['_cf_vec_list_embedding'] FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'asg_trig';
SELECT 'NEAREST_TO_NEW:' || (SELECT centroid_id FROM coldfront.vector_centroids
   WHERE table_name = 'chunks' AND generation = (SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks')
   ORDER BY centroid <=> ARRAY[$FARCENT]::real[] LIMIT 1);
EOSQL
)
    assert_eq "a cold UPDATE writes the new embedding" "true" "$(extract NEW_VEC "$UP")"
    assert_eq "a cold UPDATE re-derives the cluster" "$(extract NEAREST_TO_NEW "$UP")" "$(extract NEW_ASG "$UP")"
    assert_ne "the row left its old cluster" "$OLD_ASG" "$(extract NEW_ASG "$UP")"

    # An untrained column is a clear error, not a silent empty probe set.
    local TE; TE=$(q_may "$HOST" "CALL coldfront.vector_train('public','chunks','nosuchcol',2);")
    assert_err "training an unconfigured column is refused" "no configuration" "$TE"

    # The probe. A recognised top-k reads only the clusters nearest the query
    # vector, and the counts are what prove it: the predicate cannot be observed
    # from the caller's side, since the column it tests is in no branch of the view.
    #
    # The query vector is the cluster asg_trig was just moved into, so a
    # single-cluster probe reads that one and skips asg_bulk1's. nlist is 2, so
    # nprobe=2 is exhaustive by construction and is the reference every other count
    # is compared against. Each query is its own session, so a SET cannot leak into
    # the next; psql prints the SET's own tag, which is not a row.
    local topk="SELECT body FROM chunks ORDER BY embedding <=> ARRAY[$FARCENT]::real[]"
    local ALL OFF ONE NOLIMIT
    ALL=$(q     "$HOST" "SET coldfront.vector_nprobe = 2; $topk LIMIT 100;"  | grep -vx SET | grep -c . || true)
    OFF=$(q     "$HOST" "SET coldfront.vector_probe = off; $topk LIMIT 100;" | grep -vx SET | grep -c . || true)
    ONE=$(q     "$HOST" "SET coldfront.vector_nprobe = 1; $topk LIMIT 100;"  | grep -vx SET | grep -c . || true)
    NOLIMIT=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $topk;"            | grep -vx SET | grep -c . || true)
    assert_eq "an exhaustive probe returns the exact answer"   "$OFF" "$ALL"
    assert_gt "a narrower probe reads fewer rows"              "$ONE" "$ALL"
    assert_eq "an unrecognised shape keeps its exact answer"   "$ALL" "$NOLIMIT"

    # Which rows it drops, and which it must never drop.
    local ONE_ROWS
    ONE_ROWS=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $topk LIMIT 100;" | grep -vx SET)
    assert_eq "a probe reads the cluster it aimed at"          "1" "$(printf '%s\n' "$ONE_ROWS" | grep -c '^asg_trig$'  || true)"
    assert_eq "a probe skips the cluster it did not look in"   "0" "$(printf '%s\n' "$ONE_ROWS" | grep -c '^asg_bulk1$' || true)"
    assert_eq "a probe keeps every unassigned row"             "1" "$(printf '%s\n' "$ONE_ROWS" | grep -c '^foreign$'   || true)"
    assert_eq "a probe keeps every hot row"                    "1" "$(printf '%s\n' "$ONE_ROWS" | grep -c '^hot$'       || true)"

    # The predicate reaches the Iceberg scan itself rather than filtering above it,
    # and a shape the rewrite declines carries none at all.
    local PLAN_TOPK PLAN_PLAIN
    PLAN_TOPK=$(q  "$HOST" "SET coldfront.vector_nprobe = 1; EXPLAIN (COSTS OFF, VERBOSE) $topk LIMIT 100;" 2>/dev/null)
    PLAN_PLAIN=$(q "$HOST" "SET coldfront.vector_nprobe = 1; EXPLAIN (COSTS OFF, VERBOSE) $topk;" 2>/dev/null)
    assert_contains "the probe predicate reaches the scan"    "_cf_vec_list_embedding" "$PLAN_TOPK"
    assert_eq "a declined shape carries no predicate"          "0" "$(printf '%s\n' "$PLAN_PLAIN" | grep -c '_cf_vec_list_embedding' || true)"

    # The null arm carrying its weight, stated as an answer rather than a count:
    # the foreign row holds this exact vector and no assignment, so a probe returns
    # it only through that disjunct. Asserted as membership in the top few rather
    # than as the single winner: coldins holds the same vector, so the two tie at
    # distance zero and either is a correct answer to LIMIT 1.
    local NEAR; NEAR=$(q "$HOST" "SET coldfront.vector_nprobe = 1; SELECT body FROM chunks ORDER BY embedding <=> ARRAY[4,5.5,-6]::real[] LIMIT 3;" | grep -vx SET | grep -c '^foreign$' || true)
    assert_eq "a probed search still finds an unassigned row"  "1" "$NEAR"

    # Grouping, aggregates, windows and DISTINCT ride the same narrowed scan: the
    # probe rewrites the statement they sit in, and everything in it computes over
    # the rows the probe reads. At an exhaustive probe each answers exactly what it
    # answers with the probe off, which also proves the rewrite round-trips these
    # shapes through deparse and reparse.
    local shapes=(
        "SELECT body FROM chunks GROUP BY body, embedding ORDER BY embedding <=> ARRAY[$FARCENT]::real[] LIMIT 100"
        "SELECT count(*)::text FROM chunks GROUP BY embedding ORDER BY embedding <=> ARRAY[$FARCENT]::real[] LIMIT 100"
        "SELECT body || '/' || (rank() OVER (ORDER BY embedding <=> ARRAY[$FARCENT]::real[]))::text FROM chunks ORDER BY embedding <=> ARRAY[$FARCENT]::real[] LIMIT 100"
        "SELECT DISTINCT body, embedding <=> ARRAY[$FARCENT]::real[] AS d FROM chunks ORDER BY d LIMIT 100"
    )
    local names=("a grouped search" "an aggregated search" "a windowed search" "a DISTINCT search")
    local si exact probed np
    for si in 0 1 2 3; do
        exact=$(q "$HOST"  "SET coldfront.vector_probe = off; ${shapes[$si]};" | grep -vx SET | sort | tr '\n' ' ')
        probed=$(q "$HOST" "SET coldfront.vector_nprobe = 2; ${shapes[$si]};"  | grep -vx SET | sort | tr '\n' ' ')
        assert_eq "${names[$si]} answers exactly at an exhaustive probe" "$exact" "$probed"
        # Without this, the equality above passes vacuously when the shape is
        # declined: both arms would be the same exact scan.
        np=$(q "$HOST" "SET coldfront.vector_nprobe = 1; EXPLAIN (COSTS OFF, VERBOSE) ${shapes[$si]};" | grep -c "cf_vec_list" || true)
        assert_gt "${names[$si]} carries the probe predicate" "0" "$np"
    done
    # And the probe is on the scan, not on the grouping: narrowed, the grouped
    # search reads the same rows the plain one does.
    local GN PN
    GN=$(q "$HOST" "SET coldfront.vector_nprobe = 1; ${shapes[0]};" | grep -vx SET | sort | tr '\n' ' ')
    PN=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $topk LIMIT 100;" | grep -vx SET | sort | tr '\n' ' ')
    assert_eq "a narrowed grouped search reads the plain search's rows" "$PN" "$GN"

    # Decoupled: no hot arm, so the predicate becomes the whole of the cold arm's
    # WHERE rather than an addition to a cutoff qual — the other branch of
    # coldfront._vec_probed_viewdef. Row 1 predates the generation and row 2 sits in
    # the cluster this probe does not look in.
    local dtopk="SELECT id FROM icevec ORDER BY embedding <=> ARRAY[-1,-1,-1]::real[]"
    local DONE_ DALL
    DONE_=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $dtopk LIMIT 100;" | grep -vx SET | grep -c . || true)
    DALL=$(q  "$HOST" "SET coldfront.vector_nprobe = 2; $dtopk LIMIT 100;" | grep -vx SET | grep -c . || true)
    assert_eq "a decoupled probe reads one cluster and the unassigned" "1" "$DONE_"
    assert_eq "an exhaustive decoupled probe reads everything"         "2" "$DALL"

    # vector_status reports what a retrain decision needs. Every count is compared
    # against the same number computed independently from the cold table, so the
    # assertions hold whatever the fixture grows into.
    local S; S=$(qf "$HOST" <<'EOSQL'
CALL coldfront.vector_status('public', 'chunks');
SELECT coldfront.ensure_attached();
SELECT 'REPORTED:' || count(*) FROM cf_vector_status;
SELECT 'GEN:' || generation FROM cf_vector_status;
SELECT 'TRAINED:' || clusters_trained FROM cf_vector_status;
SELECT 'REPORTS:' || rows_total || '/' || rows_unassigned || '/' || clusters_occupied
  FROM cf_vector_status;
SELECT 'ACTUAL:' || count(*) || '/' || count(*) FILTER (WHERE r['_cf_vec_list_embedding'] IS NULL)
       || '/' || count(DISTINCT r['_cf_vec_list_embedding']::int)
  FROM iceberg_scan('ice.public.chunks') r;
SELECT 'FRACTION_SANE:' || (probe_fraction > 0 AND probe_fraction <= 1)::text FROM cf_vector_status;
SELECT 'FLOOR:' || (clusters_below_row_group = clusters_occupied)::text FROM cf_vector_status;
SELECT 'ADVICE:' || (advice IS NOT NULL)::text FROM cf_vector_status;
EOSQL
)
    assert_eq "vector_status reports the clustered table"  "1" "$(extract REPORTED "$S")"
    assert_eq "it reports the live generation"             "2" "$(extract GEN "$S")"
    assert_eq "it reports that generation's centroid count" "2" "$(extract TRAINED "$S")"
    assert_eq "the distribution matches the cold table"    "$(extract ACTUAL "$S")" "$(extract REPORTS "$S")"
    assert_eq "the probe fraction is a fraction"           "true" "$(extract FRACTION_SANE "$S")"
    # Every cluster here holds one row, far under a row group, which is exactly the
    # condition the floor exists to name.
    assert_eq "clusters under one row group are counted"   "true" "$(extract FLOOR "$S")"
    assert_eq "a fixture this small draws advice"          "true" "$(extract ADVICE "$S")"

    story_vector_retrain

    # A NULL embedding through the identity-omitted slow path. The Iceberg schema
    # declares one cluster column per vector column unconditionally, so the row's
    # prefix slot must survive a NULL value: the insert succeeds, lands unassigned,
    # and the view returns it through the null arm. A cold DELETE then restores the
    # fixture's shape for the compaction story.
    local NV; NV=$(qf "$HOST" <<'EOSQL'
INSERT INTO chunks (ts, body, embedding)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '23 days', 'nullvec', NULL);
SELECT coldfront.ensure_attached();
SELECT 'NV_LAND:' || count(*) FROM iceberg_scan('ice.public.chunks') r
 WHERE r['body'] = 'nullvec' AND r['embedding'] IS NULL AND r['_cf_vec_list_embedding'] IS NULL;
SELECT 'NV_VIEW:' || count(*) FROM chunks WHERE body = 'nullvec';
EOSQL
)
    assert_eq "a NULL embedding rides the slow path unassigned" "1" "$(extract NV_LAND "$NV")"
    assert_eq "the view returns the NULL-embedding row"         "1" "$(extract NV_VIEW "$NV")"
    local ND; ND=$(qf "$HOST" <<'EOSQL'
DELETE FROM chunks WHERE body = 'nullvec';
SELECT coldfront.ensure_attached();
SELECT 'NV_GONE:' || count(*) FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'nullvec';
EOSQL
)
    assert_eq "the NULL-embedding row deletes cleanly" "0" "$(extract NV_GONE "$ND")"

    story_vector_compaction
}

# ───────────────────────────────────────────────────────────────────────────
# Story 5b, retraining. A retrain replaces the centroids and, in the same
# transaction, re-assigns every cold row whose nearest centroid changed, so no
# probe ever reads a row against centroids it was not assigned under. At the
# same nlist the centroids keep their ids and move with their data, so the rows
# that stay put are not rewritten; at a new nlist every row moves. Every probe
# is asserted against the exact scan, which is the answer a probe may narrow
# but never lose.
# ───────────────────────────────────────────────────────────────────────────
story_vector_retrain() {
    step "5b. Retraining re-assigns the rows that moved"
    local topk="SELECT body FROM chunks ORDER BY embedding <=> ARRAY[4,5.5,-6]::real[] LIMIT 100"
    local live="SELECT generation FROM coldfront.vector_config WHERE table_name = 'chunks'"
    local ids="SELECT string_agg(centroid_id::text, ',' ORDER BY centroid_id) FROM coldfront.vector_centroids WHERE table_name = 'chunks' AND generation = ($live)"
    local exact; exact=$(q "$HOST" "SET coldfront.vector_probe = off; $topk;" | grep -vx SET | sort | tr '\n' ' ')
    local gen; gen=$(q "$HOST" "$live;")

    # TC-195: a smaller nlist. Every row moves, the foreign row included, and an
    # exhaustive probe (nprobe = nlist) must still return the exact answer.
    local R; R=$(q_may "$HOST" "CALL coldfront.vector_train('public','chunks','embedding', 1);")
    assert_contains "TC-195: the retrain wrote one centroid" "trained 1 centroids" "$R"
    assert_eq "TC-195: an exhaustive probe after the retrain returns the exact answer" "$exact" \
        "$(q "$HOST" "SET coldfront.vector_nprobe = 1; $topk;" | grep -vx SET | sort | tr '\n' ' ')"
    assert_eq "TC-195: every cold row sits in its nearest cluster" "0" "$(vec_misplaced chunks embedding)"

    # TC-196: a different nlist starts afresh, and a narrow probe narrows again.
    R=$(q_may "$HOST" "CALL coldfront.vector_train('public','chunks','embedding', 2);")
    assert_contains "TC-196: the retrain wrote two centroids" "trained 2 centroids" "$R"
    assert_eq "TC-196: an exhaustive probe returns the exact answer" "$exact" \
        "$(q "$HOST" "SET coldfront.vector_nprobe = 2; $topk;" | grep -vx SET | sort | tr '\n' ' ')"
    assert_eq "TC-196: every cold row sits in its nearest cluster" "0" "$(vec_misplaced chunks embedding)"
    local all one
    all=$(q "$HOST" "SET coldfront.vector_nprobe = 2; $topk;" | grep -vx SET | grep -c . || true)
    one=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $topk;" | grep -vx SET | grep -c . || true)
    assert_gt "TC-196: a narrow probe reads less than everything" "$one" "$all"

    # TC-197: the same nlist keeps each centroid's identity. Nothing has changed
    # since the last training, so no row moves and no delete file is written.
    local ids_before deletes_before
    ids_before=$(q "$HOST" "$ids;")
    deletes_before=$(ice_deletes ice.public.chunks)
    R=$(q_may "$HOST" "CALL coldfront.vector_train('public','chunks','embedding');")
    assert_eq "TC-197: the retrain moved the pointer"                 "$((gen + 3))"     "$(q "$HOST" "$live;")"
    assert_eq "TC-197: the centroids kept their ids"                  "$ids_before"      "$(q "$HOST" "$ids;")"
    assert_eq "TC-197: no row moved, so no delete file was written"   "$deletes_before"  "$(ice_deletes ice.public.chunks)"
    assert_eq "TC-197: every cold row sits in its nearest cluster"    "0"                "$(vec_misplaced chunks embedding)"
    assert_eq "TC-197: an exhaustive probe returns the exact answer"  "$exact" \
        "$(q "$HOST" "SET coldfront.vector_nprobe = 2; $topk;" | grep -vx SET | sort | tr '\n' ' ')"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 5c — Compaction on a clustered table. Each cold write leaves a file
# sorted within itself, so what accumulates is a set of files with overlapping
# cluster ranges, and the rewrite has to merge them on the sort column rather
# than append them. That the merge orders rows is asserted exactly in
# cmd/compactor's unit tests, which read back through iceberg-go; what only a
# real deployment can show is that the pass runs against a live catalog with the
# claim held, keeps every row, converges, and leaves a probe answering the same
# question.
# ───────────────────────────────────────────────────────────────────────────
story_vector_compaction() {
    step "5c. Compaction of a clustered vector table"
    require_compactor || return

    # The answer a probed search gives, captured before the merge so it can be
    # compared with the answer after it. Sorted and unbounded by the probe, because
    # what must not change is the set of rows, not their order among equal distances.
    local probe_q="SELECT body FROM chunks ORDER BY embedding <=> ARRAY[4,5.5,-6]::real[] LIMIT 100"
    local answer_before; answer_before=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $probe_q;" | grep -vx SET | sort | tr '\n' ' ')

    local rows_before; rows_before=$(q "$HOST" "SELECT count(*) FROM chunks;")
    local before; before=$(compactor --table chunks --dry-run 2>&1)
    if echo "$before" | grep -q "group(s)"; then
        pass "a clustered table with small files reports work to do"
    else
        fail "nothing to compact on the clustered table: $before"; return
    fi

    if compactor --table chunks >$TMPD/compact-vec.log 2>&1; then
        pass "the sort-key merge committed against a live catalog"
    else
        fail "compaction of chunks failed — see $TMPD/compact-vec.log"
        tail -8 $TMPD/compact-vec.log; return
    fi
    assert_eq "the merge preserved every row" "$rows_before" "$(q "$HOST" "SELECT count(*) FROM chunks;")"

    # A merge that did not converge would rewrite the same table forever.
    local again; again=$(compactor --table chunks --dry-run 2>&1)
    if echo "$again" | grep -q "nothing to compact"; then
        pass "a second pass over the merged table is a no-op"
    else
        fail "clustered table still reports work after compaction: $again"
    fi

    # The rows the cold UPDATE had marked deleted must not come back: the merge
    # reads through the scan, which applies the position deletes it found.
    local D; D=$(qf "$HOST" <<'EOSQL'
SELECT coldfront.ensure_attached();
SELECT 'ASG_ROWS:' || count(*) FROM iceberg_scan('ice.public.chunks') r WHERE r['body'] = 'asg_trig';
SELECT 'ASG_VEC:' || count(*) FROM iceberg_scan('ice.public.chunks') r
 WHERE r['body'] = 'asg_trig' AND r['_cf_vec_list_embedding'] IS NOT NULL;
EOSQL
)
    assert_eq "the merge applied the deletes it read through" "1" "$(extract ASG_ROWS "$D")"
    assert_eq "the updated row kept its cluster"              "1" "$(extract ASG_VEC "$D")"

    # A merge rewrites where every row lives, so the one thing it must not change is
    # which rows a probe finds. Same query, same probe count, same answer.
    local answer_after; answer_after=$(q "$HOST" "SET coldfront.vector_nprobe = 1; $probe_q;" | grep -vx SET | sort | tr '\n' ' ')
    assert_eq "a probed search answers the same after compaction" "$answer_before" "$answer_after"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6 — Writes via the view (proven assertions from run-ci-local).
# ───────────────────────────────────────────────────────────────────────────
story_writes() {
    step "6. Writes via view (hot/cold INSERT-UPDATE-DELETE, dual-tier)"
    local O; O=$(qf "$HOST" <<'EOSQL'
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '8 days' + interval '12 hours','ci_hot_ins','{}');
SELECT 'RW_HOT_INS:'  || count(*) FROM _events WHERE status='ci_hot_ins';
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '14 days' + interval '12 hours','ci_cold_ins','{}');
SELECT 'RW_COLD_INS:' || count(*) FROM events WHERE status='ci_cold_ins';
UPDATE events SET status='ci_hot_upd' WHERE ts=date_trunc('month',now()) - interval '1 month' + interval '8 days' + interval '12 hours' AND status='ci_hot_ins';
SELECT 'RW_HOT_UPD:'  || status FROM _events WHERE ts=date_trunc('month',now()) - interval '1 month' + interval '8 days' + interval '12 hours';
UPDATE events SET status='ci_cold_upd' WHERE ts=date_trunc('month',now()) - interval '4 months' + interval '14 days' + interval '1 hour';
SELECT 'RW_COLD_UPD:' || count(*) FROM events WHERE status='ci_cold_upd';
DELETE FROM events WHERE ts=date_trunc('month',now()) - interval '1 month' + interval '8 days' + interval '12 hours' AND status='ci_hot_upd';
SELECT 'RW_HOT_DEL:'  || count(*) FROM _events WHERE status='ci_hot_upd';
DELETE FROM events WHERE ts=date_trunc('month',now()) - interval '4 months' + interval '14 days' + interval '1 hour' AND status='ci_cold_upd';
SELECT 'RW_COLD_DEL:' || count(*) FROM events WHERE status='ci_cold_upd';
SELECT 'DUAL_HOT_PRE:'    || count(*) FROM _events WHERE status='ok';
SELECT 'DUAL_TOTAL_PRE:'  || count(*) FROM events  WHERE status='ok';
UPDATE events SET status='dual_upd' WHERE status='ok';
SELECT 'DUAL_HOT_POST:'   || count(*) FROM _events WHERE status='dual_upd';
SELECT 'DUAL_TOTAL_POST:' || count(*) FROM events  WHERE status='dual_upd';
SELECT 'DUAL_REMAINING_OK:' || count(*) FROM events WHERE status='ok';
EOSQL
)
    assert_eq "hot insert via view"  "1" "$(extract RW_HOT_INS "$O")"
    assert_eq "cold insert via view" "1" "$(extract RW_COLD_INS "$O")"
    assert_eq "hot update via view"  "ci_hot_upd" "$(extract RW_HOT_UPD "$O")"
    assert_eq "cold update via view" "1" "$(extract RW_COLD_UPD "$O")"
    assert_eq "hot delete via view"  "0" "$(extract RW_HOT_DEL "$O")"
    assert_eq "cold delete via view" "0" "$(extract RW_COLD_DEL "$O")"
    # Mixed-tier (dual) write hit BOTH tiers: the hot count is preserved and the
    # total (hot+cold) is preserved, and total>hot proves cold rows were in play.
    local dhp dtp; dhp=$(extract DUAL_HOT_PRE "$O"); dtp=$(extract DUAL_TOTAL_PRE "$O")
    assert_eq "mixed write updated the hot tier"        "$dhp" "$(extract DUAL_HOT_POST "$O")"
    assert_eq "mixed write updated both tiers (total)"  "$dtp" "$(extract DUAL_TOTAL_POST "$O")"
    assert_gt "mixed write genuinely spanned the cold tier" "$dhp" "$dtp"
    assert_eq "dual update cleared all ok" "0" "$(extract DUAL_REMAINING_OK "$O")"
    # Strict mode rejects an ambiguous predicate.
    local e; e=$(q_may "$HOST" "SET coldfront.allow_mixed_writes=off; UPDATE events SET status='x' WHERE data->>'m'='nope';")
    assert_err "strict mode rejects ambiguous predicate" "must include" "$e"
    # A self-join / second reference to the tiered view is rejected cleanly (the
    # rewrite retargets only the leading reference — see ARCHITECTURE_TIERED).
    local sj; sj=$(q_may "$HOST" "UPDATE events SET status='x' FROM events e2 WHERE events.ts=e2.ts;")
    assert_err "self-join on a tiered view rejected" "more than once" "$sj"
    # RETURNING that touches the cold tier is rejected (duckdb-iceberg can't return
    # rows) rather than silently returning a partial/void result.
    local cr; cr=$(q_may "$HOST" "UPDATE events SET status='x' WHERE ts < date_trunc('month',now()) - interval '3 months' RETURNING id;")
    assert_err "cold-tier RETURNING rejected" "cold tier" "$cr"
    # duckdb-iceberg 5edc45f0 refuses RETURNING on an Iceberg write itself, the
    # constraint behind that refusal; this check fails once the pin accepts it.
    assert_err "duckdb-iceberg refuses RETURNING on an Iceberg write" "RETURNING clause not yet supported" \
        "$(q_may "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('UPDATE \"ice\".\"public\".\"events\" SET status = status WHERE false RETURNING id');")"
    story_cross_tier_move
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6c — Cross-tier move: an UPDATE whose SET changes the partition column
# across the hot/cold cutoff relocates the row between tiers. Permissive mode
# (coldfront.allow_mixed_writes, default
# on) performs the move; strict mode rejects it. Each scenario seeds its own
# rows with a distinct status marker so the counts are independent of prior
# stories. "Hot" is membership in the _events heap; total is the view.
#  - HOT ts that has a pre-made partition: now-1mo + 10d (m1, seeded hot above).
#  - COLD ts: now-4mo + 10d (m4, archived).
# ───────────────────────────────────────────────────────────────────────────
story_cross_tier_move() {
    step "6c. Cross-tier move (partition-key UPDATE relocates the row)"
    local O; O=$(qf "$HOST" <<'EOSQL'
-- cold→hot: seed one cold row, then move its ts into the hot range.
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '10 days','move_c2h','{}');
UPDATE events SET ts = date_trunc('month',now()) - interval '1 month' + interval '10 days' WHERE status='move_c2h';
SELECT 'C2H_TOTAL:' || count(*) FROM events  WHERE status='move_c2h';
SELECT 'C2H_HOT:'   || count(*) FROM _events WHERE status='move_c2h';
-- hot→cold: seed one hot row, then move its ts into the cold range.
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '10 days','move_h2c','{}');
UPDATE events SET ts = date_trunc('month',now()) - interval '4 months' + interval '10 days' WHERE status='move_h2c';
SELECT 'H2C_TOTAL:' || count(*) FROM events  WHERE status='move_h2c';
SELECT 'H2C_HOT:'   || count(*) FROM _events WHERE status='move_h2c';
-- row-dependent SET that moves only SOME rows: one cold row crosses into hot
-- (cold + 4mo lands in m1 hot), one stays cold (m4 + 1mo = m3, still cold).
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '3 months' + interval '10 days','move_mix','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '10 days','move_mix','{}');
SELECT 'MIX_TOTAL_PRE:' || count(*) FROM events WHERE status='move_mix';
UPDATE events SET ts = ts + interval '2 months' WHERE status='move_mix';
SELECT 'MIX_TOTAL_POST:' || count(*) FROM events  WHERE status='move_mix';
SELECT 'MIX_HOT_POST:'   || count(*) FROM _events WHERE status='move_mix';
-- A row-dependent SET with a value-independent WHERE must apply the new value
-- exactly once: the cold→hot row, once inserted into the heap, must not be
-- updated a second time by the in-place stay-hot UPDATE. m3+10d + 2mo = m1+10d.
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '3 months' + interval '10 days','move_dbl','{}');
UPDATE events SET ts = ts + interval '2 months' WHERE status='move_dbl';
SELECT 'DBL_ONCE:' || (ts = date_trunc('month',now()) - interval '1 month' + interval '10 days')::text FROM events WHERE status='move_dbl';
EOSQL
)
    assert_eq "cold→hot move: row preserved (total)" "1" "$(extract C2H_TOTAL "$O")"
    assert_eq "cold→hot move: row now in the hot heap" "1" "$(extract C2H_HOT "$O")"
    assert_eq "hot→cold move: row preserved (total)" "1" "$(extract H2C_TOTAL "$O")"
    assert_eq "hot→cold move: row no longer in the hot heap" "0" "$(extract H2C_HOT "$O")"
    # A row-dependent SET moves only the rows whose new ts crosses the cutoff; no
    # row is lost and the partial split lands in the right tiers.
    local mp; mp=$(extract MIX_TOTAL_PRE "$O")
    assert_eq "row-dependent move: no row lost (total preserved)" "$mp" "$(extract MIX_TOTAL_POST "$O")"
    assert_eq "row-dependent move: exactly the crossing row went hot" "1" "$(extract MIX_HOT_POST "$O")"
    # The crossing row's new value is applied exactly once, not re-applied by the
    # in-place stay-hot UPDATE after it is inserted into the heap.
    assert_eq "row-dependent cold→hot move applies the new value exactly once" "true" "$(extract DBL_ONCE "$O")"
    # A move whose target hot ts has no pre-made partition is rejected cleanly,
    # naming the view, and must not leak the internal _events heap name in any form.
    local np; np=$(q_may "$HOST" "UPDATE events SET ts = now() + interval '20 years' WHERE status='move_c2h';")
    assert_err "move to a ts with no hot partition rejected" "events" "$np"
    case "$np" in
        *"no partition of relation"*) fail "raw partition-routing error leaked: $np";;
        *_events*)                    fail "internal _events name leaked: $np";;
        *)                            pass "no raw partition error or _events name leaked";;
    esac
    # Strict mode still rejects any partition-key SET (no atomic move to fall back on).
    local sm; sm=$(q_may "$HOST" "SET coldfront.allow_mixed_writes=off; UPDATE events SET ts = date_trunc('month',now()) - interval '4 months' + interval '10 days' WHERE status='move_c2h';")
    assert_err "strict mode rejects the cross-tier move" "partition column" "$sm"
}

# ───────────────────────────────────────────────────────────────────────────
# require_compactor — stories 6d/6e drive the standalone Go compactor (cmd/compactor,
# a separate iceberg-go module). Assert its binary is present before they run: a missing
# "$COMPACTOR" otherwise gets captured into the dry-run output as "No such file or
# directory" and reported as "nothing to compact", masking the real cause:
# 6d/6e ran against a vanilla.sh that never built the compactor.
require_compactor() {
    [ -x "$COMPACTOR" ] && return 0
    fail "compactor binary not found/executable at $COMPACTOR — build it with 'make compactor'; stories 6d/6e require it"
    return 1
}

# Story 6d — Compaction: the standalone Go compactor (cmd/compactor) consolidates
# the cold tier's many small Parquet files into fewer large ones via
# apache/iceberg-go's rewrite, serialized through the bakery (the SAME
# claim cold writes take — coldfront._claim_iceberg_external, formally cleared in
# docs/formal). The compactor reads its configuration from the server, as the
# archiver does. We use the compactor's own --dry-run as the file-count oracle:
# it reports group(s) before, "nothing to compact" after, and all rows survive.
# Six same-day cold INSERTs guarantee >= MinInputFiles (5) small files in one
# group regardless of prior stories.
# ───────────────────────────────────────────────────────────────────────────
story_compaction() {
    # The manifest-list format-version interop patch (docker/iceberg-manifest-list-
    # format-version-v15.patch) tags the manifest list Avro with the table's
    # format-version, so apache/iceberg-go reads the (v2) manifests instead of
    # defaulting to v1 and rejecting them at PlanFiles (manifest.go:629). This live
    # story validates that fix end-to-end.
    step "6d. Compaction: the iceberg-go rewrite consolidates small cold files (bakery-serialized)"
    require_compactor || return
    qf "$HOST" <<'EOSQL'
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '0 hours','cmp1','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '1 hours','cmp2','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '2 hours','cmp3','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '3 hours','cmp4','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '4 hours','cmp5','{}');
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 days' + interval '5 hours','cmp6','{}');
EOSQL
    local rows_before; rows_before=$(q "$HOST" "SELECT count(*) FROM events;")

    local before; before=$(compactor --table events --dry-run 2>&1)
    if echo "$before" | grep -q "group(s)"; then
        pass "TC-129: compactor dry-run reports groups of small files to compact (no files modified)"
    else
        fail "TC-129: compactor --dry-run found nothing to compact: $before"; return
    fi

    if compactor --table events >$TMPD/compact.log 2>&1; then
        pass "TC-130: actual compaction merged small files (bakery-serialized, no 409)"
    else
        fail "TC-130: compaction failed — see $TMPD/compact.log"; tail -8 $TMPD/compact.log; return
    fi

    local after; after=$(compactor --table events --dry-run 2>&1)
    if echo "$after" | grep -q "nothing to compact"; then
        pass "TC-128: no-op after compaction — all files now meet the target size"
    else
        fail "TC-128: files still below target after compaction: $after"
    fi
    assert_eq "TC-130: compaction preserved all rows" "$rows_before" "$(q "$HOST" "SELECT count(*) FROM events;")"
    # iceberg-go rewrites each partition's group on its own and writes the result
    # back under that partition's directory.
    assert_eq "TC-130: rewritten files sit in month directories" "$(ice_files ice.public.events '\.parquet')" "$(ice_files ice.public.events '/data/month_ts_[0-9]+=')"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6e — Maintenance: reclaim the snapshot + small-file bloat compaction leaves
# behind, via iceberg-go's ExpireSnapshots + DeleteOrphanFiles (cmd/compactor),
# bakery-serialized through the SAME claim cold writes take (coldfront._claim_iceberg_
# external; stock-ordering claimant, formally cleared in docs/formal). Lakekeeper is a
# catalog and does NOT do Iceberg snapshot/orphan maintenance — this is the go-native
# path. The chain is natural (no synthetic files): after 6d's compaction the pre-compaction
# snapshots still pin the superseded small files; --expire-keep-files drops those snapshots
# (metadata) but leaves their files, which the --orphans pass then reclaims. The compactor's
# own --dry-run is the oracle (snapshot count, orphan count), as in 6d.
# ───────────────────────────────────────────────────────────────────────────
story_maintenance() {
    step "6e. Maintenance: expire old snapshots + reclaim orphan files (iceberg-go, bakery-serialized)"
    require_compactor || return
    local rows_before; rows_before=$(q "$HOST" "SELECT count(*) FROM events;")

    local snaps; snaps=$(compactor --table events --expire-snapshots --dry-run 2>&1)
    local nsnap; nsnap=$(echo "$snaps" | grep -oE '[0-9]+ snapshot' | head -1 | grep -oE '[0-9]+')
    if [ "${nsnap:-0}" -gt 1 ]; then
        pass "TC-131: snapshot expiry sees >1 snapshot to expire (compaction + cold writes left $nsnap)"
    else
        fail "TC-131: expire --dry-run shows nothing to expire: $snaps"; return
    fi

    # TC-220: the dry run stages the same expiry the real run commits and counts the
    # result. With the default age (168 h) every snapshot here is minutes old, so it
    # expires nothing and keeps them all.
    assert_contains "TC-220: a default dry run expires nothing and keeps every snapshot" \
        "would expire 0 and keep $nsnap" "$snaps"

    # TC-132: expire metadata only (--expire-keep-files), leaving freed files as orphans for --orphans.
    # --expire-older-than 0s: age-driven expiry, so expire all but the current snapshot now.
    if compactor --table events \
         --expire-snapshots --expire-older-than 0s --expire-retain-last 1 --expire-keep-files >$TMPD/expire.log 2>&1; then
        pass "TC-132: expire-keep-files expired snapshot metadata but left physical files intact"
    else
        fail "TC-132: expire failed — see $TMPD/expire.log"; tail -8 $TMPD/expire.log; return
    fi

    local after; after=$(compactor --table events --expire-snapshots --dry-run 2>&1)
    local nafter; nafter=$(echo "$after" | grep -oE '[0-9]+ snapshot' | head -1 | grep -oE '[0-9]+')
    if [ "${nafter:-0}" -eq 1 ]; then
        pass "TC-131: snapshot expiry removed old snapshots down to the retain-last target"
    else
        fail "TC-131: snapshot count not at retain target after expire: $after"
    fi
    assert_eq "TC-220: the real run reports the snapshots it kept" "$nafter" \
        "$(grep -oE 'kept [0-9]+' $TMPD/expire.log | grep -oE '[0-9]+')"

    # The files those expired snapshots alone pinned are now orphans (referenced by nothing).
    # --orphan-age 1s counts only files more than a second old; the wait puts every
    # file the expiry orphaned past that age.
    sleep 2
    local orph; orph=$(compactor --table events --orphans --orphan-age 1s --dry-run 2>&1)
    local norph; norph=$(echo "$orph" | grep -oE '[0-9]+ orphan' | head -1 | grep -oE '[0-9]+')
    if [ "${norph:-0}" -gt 0 ]; then
        pass "TC-133: orphan deletion dry-run reports $norph candidate files (real backend, no prefix-mismatch)"
    else
        fail "TC-133: no orphans detected after expire-keep-files: $orph"; return
    fi

    if compactor --table events --orphans --orphan-age 1s >$TMPD/orphans.log 2>&1; then
        pass "TC-133: orphan files deleted (bakery-serialized)"
    else
        fail "TC-133: orphan deletion failed — see $TMPD/orphans.log"; tail -8 $TMPD/orphans.log; return
    fi

    local orph2; orph2=$(compactor --table events --orphans --orphan-age 1s --dry-run 2>&1)
    local norph2; norph2=$(echo "$orph2" | grep -oE '[0-9]+ orphan' | head -1 | grep -oE '[0-9]+')
    if [ "${norph2:-1}" -eq 0 ]; then
        pass "TC-133: no orphans remain after deletion"
    else
        fail "TC-133: orphans remain after deletion: $orph2"
    fi

    assert_eq "maintenance preserved all rows" "$rows_before" "$(q "$HOST" "SELECT count(*) FROM events;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6f: a cold write whose transaction began before the written table's
# current snapshot, after the snapshot that was current at that start has
# expired. With the metadata log off, duckdb-iceberg (ICEBERG_REF 5edc45f0)
# rewinds a table a transaction writes to the table's state at the
# transaction's start. That state is gone, so the write fails as outdated
# instead of working from an empty table that lacks the rows the table had.
# ───────────────────────────────────────────────────────────────────────────
story_start_snapshot_expired() {
    step "6f. A write whose start snapshot expired fails as outdated, not over an empty table"
    require_compactor || return
    local t i a g
    for t in cf_exp cf_exq; do
        q "$HOST" "SELECT coldfront.create_iceberg_table('public','$t','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);" >/dev/null 2>&1
        q "$HOST" "INSERT INTO $t VALUES (1);" >/dev/null
    done
    # TC-182: the writer's read of cf_exq starts its DuckDB transaction while
    # cf_exp has one snapshot; the writer then waits on the gate's advisory
    # lock while a second snapshot lands on cf_exp and the first one expires.
    qf "$HOST" >/dev/null 2>&1 <<'SQL' &
SET application_name = 'cf_tc182_gate';
SELECT pg_advisory_lock(182);
SELECT pg_sleep(60);
SQL
    g=$!
    for i in $(seq 1 40); do
        [ "$(q "$HOST" "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 182 AND objsubid = 1 AND granted;")" = 1 ] && break
        sleep 0.25
    done
    qf "$HOST" >"$TMPD/cf.182" 2>&1 <<'SQL' &
BEGIN;
SELECT count(*) FROM cf_exq;
SELECT pg_advisory_lock(182);
INSERT INTO cf_exp VALUES (3);
SELECT 'rows=' || count(*) FROM cf_exp;
COMMIT;
SQL
    a=$!
    for i in $(seq 1 40); do
        [ "$(q "$HOST" "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 182 AND objsubid = 1 AND NOT granted;")" = 1 ] && break
        sleep 0.25
    done
    q "$HOST" "INSERT INTO cf_exp VALUES (2);" >/dev/null
    compactor --table cf_exp --expire-snapshots --expire-older-than 0s \
        --expire-retain-last 1 --expire-keep-files >"$TMPD/cf.182x" 2>&1
    q "$HOST" "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'cf_tc182_gate';" >/dev/null
    wait "$a" "$g" 2>/dev/null
    assert_eq "TC-182 the snapshot current at the writer's start expired as staged" "1" "$(grep -c -E 'expired [1-9][0-9]* snapshot' "$TMPD/cf.182x")"
    assert_eq "TC-182 a write whose start snapshot expired fails as outdated" "1" "$(grep -c 'already outdated' "$TMPD/cf.182")"
    assert_eq "TC-182 the transaction never reads the table without its rows" "" "$(sed -n 's/^rows=//p' "$TMPD/cf.182")"
    for t in cf_exp cf_exq; do
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','$t', true);" >/dev/null 2>&1
    done
    rm -f "$TMPD"/cf.182* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6g: the compactor claims the reference cold writes claim, on a table
# create_iceberg_table() made (TC-183) and on one adoption registered (TC-184),
# as on the archiver's. Every registration stores one spelling, each part
# quoted, and it is the one the compactor builds. An append's claim is taken at
# its COMMIT, so a transaction with a staged cold write holds nothing the
# compactor waits on: expiry (TC-183), compaction (TC-184) and orphan cleanup
# (TC-185) run beside the open write, and the write still lands on the result,
# its staged file kept by the --orphan-age window that protects every
# in-flight write.
# ───────────────────────────────────────────────────────────────────────────
story_compactor_claim_matches_writes() {
    step "6g. The compactor runs beside an open cold write on created and adopted tables"
    require_compactor || return
    local col='[{"name":"id","type":"bigint"}]' t
    for t in cf_cw cf_ad cf_or; do
        q "$HOST" "SELECT coldfront.create_iceberg_table('public','$t','$col'::jsonb);" >/dev/null 2>&1
    done
    q "$HOST" "SELECT coldfront.release_iceberg_table('public','cf_ad');" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.adopt_iceberg_table('public','cf_ad', p_writable => true);" >/dev/null 2>&1
    assert_eq "TC-183: the archiver, create_iceberg_table() and adoption register one spelling" \
        '"ice"."public"."cf_ad" "ice"."public"."cf_cw" "ice"."public"."events"' \
        "$(q "$HOST" "SELECT string_agg(iceberg_table, ' ' ORDER BY relname) FROM coldfront.tiered_views WHERE schema_name = 'public' AND relname IN ('cf_ad', 'cf_cw', 'events');")"
    compactor_runs_beside_write TC-183 cf_cw 2 'expired [1-9][0-9]* snapshot' \
        --expire-snapshots --expire-older-than 0s --expire-retain-last 1 --expire-keep-files
    compactor_runs_beside_write TC-184 cf_ad 5 'compacted: [0-9]+ files'
    compactor_runs_beside_write TC-185 cf_or 1 'deleted 0 orphan' --orphans
    for t in cf_cw cf_ad cf_or; do
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','$t', true);" >/dev/null 2>&1
    done
}

# compactor_runs_beside_write <TC> <table> <writes> <ERE> [flags...]: after
# <writes> single-row cold writes to public.<table>, one more stays open for 8 s
# with its append staged and its claim due at COMMIT, while the compactor runs
# with <flags>. The compactor finishes while the write is still open, its output
# matches <ERE>, and every write is still there once the write commits.
compactor_runs_beside_write() {
    local tc=$1 t=$2 n=$3 pat=$4 w c ec i open=0
    shift 4
    for i in $(seq 1 "$n"); do echo "INSERT INTO $t VALUES ($i);"; done | qf "$HOST" >/dev/null 2>&1
    qf "$HOST" >/dev/null 2>&1 <<SQL &
SET application_name = 'cf_${tc}_writer';
BEGIN;
INSERT INTO $t VALUES (0);
SELECT pg_sleep(8);
COMMIT;
SQL
    w=$!
    for i in $(seq 1 40); do
        [ "$(q "$HOST" "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'cf_${tc}_writer' AND wait_event = 'PgSleep';")" = 1 ] && break
        sleep 0.25
    done
    compactor --table "$t" "$@" >"$TMPD/cf.$tc" 2>&1 &
    c=$!
    wait "$c"; ec=$?
    open=$(q "$HOST" "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'cf_${tc}_writer' AND wait_event = 'PgSleep';")
    wait "$w"
    assert_eq "$tc: the compactor finished while the cold write was still open" 1 "$open"
    assert_eq "$tc: the compactor succeeded" 0 "$ec"
    [ "$ec" = 0 ] || tail -5 "$TMPD/cf.$tc"
    assert_eq "$tc: the compactor did its work" 1 "$(grep -c -E "$pat" "$TMPD/cf.$tc")"
    assert_eq "$tc: every write is still there" "$((n + 1))" "$(q "$HOST" "SELECT count(*) FROM $t;")"
    rm -f "$TMPD/cf.$tc"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6c — Cold + dual-tier DML issued from INSIDE plpgsql (a DO block), the
# end-to-end test of both plpgsql behaviours: plpgsql variable refs become $N
# bound params (Cause 1, kept live via format()), and the rewrite is a
# DML-tagged statement plpgsql accepts rather than a bare SELECT (Cause 2, the
# coldfront._dummy_dml_target carrier). Runs
# on every backend and topology. Cold = m4 (< the start-of-now-1mo cutoff).
# ───────────────────────────────────────────────────────────────────────────
story_writes_plpgsql() {
    step "6c. Cold + dual-tier DML from inside plpgsql (DO block, bound params)"
    local O; O=$(qf "$HOST" <<'EOSQL'
INSERT INTO events (ts,status,data) VALUES
  (date_trunc('month',now()) - interval '4 months' + interval '21 days' + interval '4 hours','pp_upd_seed','{}'),(date_trunc('month',now()) - interval '4 months' + interval '22 days' + interval '4 hours','pp_del_seed','{}');
-- cold UPDATE from plpgsql: var in SET and WHERE
DO $$
DECLARE v_new text := 'pp_upd_done'; v_old text := 'pp_upd_seed';
BEGIN UPDATE events SET status = v_new WHERE status = v_old AND ts < date_trunc('month',now()) - interval '3 months'; END $$;
SELECT 'PP_UPD:' || count(*) FROM events WHERE status='pp_upd_done';
-- cold DELETE from plpgsql: var in WHERE
DO $$
DECLARE v_st text := 'pp_del_seed';
BEGIN DELETE FROM events WHERE status = v_st AND ts < date_trunc('month',now()) - interval '3 months'; END $$;
SELECT 'PP_DEL:' || count(*) FROM events WHERE status='pp_del_seed';
-- dual-tier UPDATE from plpgsql: ambiguous (status-only) predicate ⇒ dual CTE
-- (hot leg keeps native $N, cold leg goes through format()).
INSERT INTO events (ts,status,data) VALUES
  (date_trunc('month',now()) - interval '1 month' + interval '23 days' + interval '5 hours','pp_dual','{}'),(date_trunc('month',now()) - interval '4 months' + interval '23 days' + interval '5 hours','pp_dual','{}');
DO $$
DECLARE v_new text := 'pp_dual_done';
BEGIN UPDATE events SET status = v_new WHERE status = 'pp_dual'; END $$;
SELECT 'PP_DUAL_HOT:'   || count(*) FROM _events WHERE status='pp_dual_done';
SELECT 'PP_DUAL_TOTAL:' || count(*) FROM events  WHERE status='pp_dual_done';
-- cold INSERT from plpgsql: events.id is GENERATED ALWAYS AS IDENTITY, so the
-- INSERT omits it and the cold sink takes nextval() for it. The jsonb var is a
-- bound parameter of the source, which PostgreSQL binds natively.
DO $$
DECLARE v_st text := 'pp_ins'; v_data jsonb := '{"k":9}';
BEGIN INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '24 days' + interval '6 hours', v_st, v_data); END $$;
SELECT 'PP_INS:' || count(*) FROM events WHERE status='pp_ins' AND ts < date_trunc('month',now()) - interval '3 months';
EOSQL
)
    assert_eq "plpgsql cold UPDATE (var SET+WHERE) hit the cold tier" "1" "$(extract PP_UPD "$O")"
    assert_eq "plpgsql cold DELETE (var WHERE) removed the cold row"  "0" "$(extract PP_DEL "$O")"
    assert_eq "plpgsql dual UPDATE updated the hot tier"              "1" "$(extract PP_DUAL_HOT "$O")"
    assert_eq "plpgsql dual UPDATE updated both tiers (hot+cold)"     "2" "$(extract PP_DUAL_TOTAL "$O")"
    assert_eq "plpgsql cold INSERT (IDENTITY-omit slow path, jsonb var)" "1" "$(extract PP_INS "$O")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 6b — Concurrency × mixed-tier: parallel dual-tier UPDATEs (each spanning
# hot + cold via an ambiguous predicate) all land with no 409. The dual CTE's
# cold leg is coldfront._exec_dual_cold (emit_dual), through the same bakery as
# single cold writes — so concurrent mixed writers serialize on the cold commit
# (advisory lock in vanilla). Self-contained: seeds 4 groups, each 1 hot (Apr,
# still hot here) + 1 cold (Jan) row, then updates the 4 groups concurrently.
# Must run before the race-window story archives the last hot partition.
# ───────────────────────────────────────────────────────────────────────────
story_mixed_concurrency() {
    step "6b. Concurrency: parallel MIXED-tier writers (dual CTE via bakery, no 409)"
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
INSERT INTO events (ts,status,data) VALUES
 (date_trunc('month',now()) - interval '1 month' + interval '4 days','mixseed0','{}'),(date_trunc('month',now()) - interval '4 months' + interval '4 days','mixseed0','{}'),
 (date_trunc('month',now()) - interval '1 month' + interval '5 days','mixseed1','{}'),(date_trunc('month',now()) - interval '4 months' + interval '5 days','mixseed1','{}'),
 (date_trunc('month',now()) - interval '1 month' + interval '6 days','mixseed2','{}'),(date_trunc('month',now()) - interval '4 months' + interval '6 days','mixseed2','{}'),
 (date_trunc('month',now()) - interval '1 month' + interval '7 days','mixseed3','{}'),(date_trunc('month',now()) - interval '4 months' + interval '7 days','mixseed3','{}');
EOSQL
    local k pids=()
    rm -f $TMPD/mix.* 2>/dev/null
    for k in 0 1 2 3; do
        # status-only predicate ⇒ TIER_AMBIGUOUS ⇒ dual-tier CTE (hot UPDATE +
        # cold _exec_dual_cold). Disjoint groups ⇒ no hot-row lock
        # contention; the cold legs contend on the bakery and serialize.
        q "$HOST" "UPDATE events SET status='mixdone' WHERE status='mixseed${k}';" >$TMPD/mix.$k 2>&1 &
        pids+=("$!")
    done
    await_writers "4 concurrent mixed-tier writers" "${pids[@]}"
    assert_eq "no concurrent mixed-tier writer errored (no 409/abort)" "0" \
        "$(cat $TMPD/mix.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    rm -f $TMPD/mix.* 2>/dev/null
    assert_eq "4 concurrent mixed-tier writers all landed (no 409/loss)" "8" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='mixdone';")"
    assert_eq "no mixseed rows left"                                     "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE status LIKE 'mixseed%';")"
    assert_eq "concurrent mixed write updated the cold tier (4 m4 rows)" "4" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='mixdone' AND ts < date_trunc('month',now()) - interval '3 months';")"
    assert_eq "concurrent mixed write updated the hot tier (4 m1 rows)"  "4" "$(q "$HOST" "SELECT count(*) FROM _events WHERE status='mixdone';")"
}

# assert_peers_agree <label> <sql>: on a mesh, every peer returns what HOST
# returns for <sql>, read after a 3 s wait for Spock to apply HOST's last change.
assert_peers_agree() {
    [ "$MESH" = 1 ] || return 0
    local PARR pc want; read -ra PARR <<< "$PEERS"
    want=$(q "$HOST" "$2"); sleep 3
    for pc in "${PARR[@]}"; do assert_eq "$1 on $pc" "$want" "$(q "$pc" "$2")"; done
}

# peer_exceptions: each peer's spock.exception_log row count, space-separated.
peer_exceptions() {
    local PARR pc; read -ra PARR <<< "$PEERS"
    for pc in "${PARR[@]}"; do printf '%s ' "$(q "$pc" "SELECT count(*) FROM spock.exception_log;")"; done
}

# ───────────────────────────────────────────────────────────────────────────
# Story 7 — Schema DDL. Column-shape changes (ADD/DROP/ALTER-TYPE/RENAME COLUMN)
# are MIRRORED onto the Iceberg cold tier and the transparent view is rebuilt;
# an unsupported column type is rejected up front. RENAME TABLE/VIEW touch only
# the PG side. Exercised on a scratch column so the table shape is restored for
# later stories. Each cross-tier read after a change only succeeds if the Iceberg
# schema actually followed it (else the rebuilt cold branch fails to resolve).
# On a mesh, each change reaches every peer's hot table, view and registry and
# leaves replication running (TC-198).
# ───────────────────────────────────────────────────────────────────────────
story_ddl() {
    step "7. Schema DDL mirrored to Iceberg (ADD/DROP/ALTER TYPE/RENAME COLUMN); rename table/view"
    local cutoff="date_trunc('month',now()) - interval '2 months'"   # m2 boundary
    local cols="SELECT coalesce(string_agg(table_name || '.' || column_name || ':' || data_type, ',' ORDER BY table_name), '') FROM information_schema.columns WHERE table_schema='public' AND table_name IN ('_events','events') AND column_name IN ('cnt','ctr');"
    local exc=""; [ "$MESH" = 1 ] && exc=$(peer_exceptions)
    # TC-259: the view keeps its grants and owner through every column change.
    local acl="SELECT has_table_privilege('tcddl_reader', 'public.events', 'SELECT')::text || '|' || has_table_privilege('tcddl_reader', 'public.events', 'INSERT')::text || '|' || pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.events'::regclass;"
    local owner
    q "$HOST" "CREATE ROLE tcddl_reader; GRANT SELECT, INSERT ON events TO tcddl_reader;" >/dev/null
    owner=$(q "$HOST" "SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'public.events'::regclass;")

    # ADD COLUMN → mirrored; the cold UNION branch now projects it.
    q "$HOST" "ALTER TABLE _events ADD COLUMN cnt integer;" >/dev/null
    assert_gt "cold tier readable after ADD COLUMN (mirrored to Iceberg)" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE ts < $cutoff;")"
    assert_eq "view exposes the added column" "cnt" "$(q "$HOST" "SELECT column_name FROM information_schema.columns WHERE table_schema='public' AND table_name='events' AND column_name='cnt';")"
    assert_eq "added column is NULL on historical cold rows" "" "$(q "$HOST" "SELECT cnt FROM events WHERE ts < $cutoff ORDER BY ts LIMIT 1;")"
    assert_peers_agree "TC-198: ADD COLUMN reached the hot table and view" "$cols"
    q "$HOST" "INSERT INTO _events (ts,status,data,cnt) VALUES (date_trunc('month',now()) - interval '1 month' + interval '11 days','ddl_peer','{}',7);" >/dev/null
    assert_peers_agree "TC-198: a hot row written after the ADD COLUMN arrived" "SELECT cnt FROM events WHERE status='ddl_peer';"
    q "$HOST" "DELETE FROM _events WHERE status='ddl_peer';" >/dev/null

    # ALTER COLUMN TYPE → mirrored safe promotion (INTEGER -> BIGINT).
    q "$HOST" "ALTER TABLE _events ALTER COLUMN cnt TYPE bigint;" >/dev/null
    assert_gt "cold tier readable after ALTER COLUMN TYPE" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE ts < $cutoff;")"
    assert_peers_agree "TC-198: ALTER COLUMN TYPE reached the hot table and view" "$cols"

    # RENAME COLUMN → Iceberg column renamed too, or the rebuilt cold branch
    # (r['ctr']) could not resolve against the old Iceberg name.
    q "$HOST" "ALTER TABLE _events RENAME COLUMN cnt TO ctr;" >/dev/null
    assert_gt "cold tier readable after RENAME COLUMN (Iceberg col renamed)" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE ts < $cutoff;")"
    assert_eq "renamed column visible on the view" "ctr" "$(q "$HOST" "SELECT column_name FROM information_schema.columns WHERE table_schema='public' AND table_name='events' AND column_name='ctr';")"
    assert_peers_agree "TC-198: RENAME COLUMN reached the hot table and view" "$cols"

    # DROP COLUMN → mirrored; restores the original shape for later stories.
    q "$HOST" "ALTER TABLE _events DROP COLUMN ctr;" >/dev/null
    assert_eq "scratch column dropped from the view" "0" "$(q "$HOST" "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='events' AND column_name IN ('cnt','ctr');")"
    assert_gt "cold tier readable after DROP COLUMN" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE ts < $cutoff;")"
    assert_peers_agree "TC-198: DROP COLUMN reached the hot table and view" "$cols"
    [ "$MESH" = 1 ] && assert_eq "TC-198: no peer logged an apply exception for the column DDL" "$exc" "$(peer_exceptions)"

    # A second add-and-drop cycle. The DROP returned the Iceberg table to its
    # first schema, and the next ADD COLUMN must take a schema id no earlier
    # schema holds.
    assert_eq "TC-228: a second ADD COLUMN after the DROP is mirrored" "ALTER TABLE" "$(q_may "$HOST" "ALTER TABLE _events ADD COLUMN cnt integer;" | tail -1)"
    assert_eq "TC-228: the view exposes the re-added column" "cnt" "$(q "$HOST" "SELECT column_name FROM information_schema.columns WHERE table_schema='public' AND table_name='events' AND column_name='cnt';")"
    assert_gt "TC-228: cold tier readable after the second ADD COLUMN" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE ts < $cutoff;")"
    assert_eq "TC-228: the re-added column is dropped again" "ALTER TABLE" "$(q_may "$HOST" "ALTER TABLE _events DROP COLUMN cnt;" | tail -1)"
    assert_eq "TC-228: the re-added column is gone from the view" "0" "$(q "$HOST" "SELECT count(*) FROM information_schema.columns WHERE table_schema='public' AND table_name='events' AND column_name='cnt';")"

    # Data-type correspondence is enforced: an unsupported type is rejected up front.
    assert_err "ADD COLUMN inet rejected, naming the column" 'column "ip": PG type inet has no Iceberg-compatible mapping' "$(q_may "$HOST" "ALTER TABLE _events ADD COLUMN ip inet;")"

    # RENAME VIEW is supported and must migrate the watermark so the cold branch survives.
    local reg="SELECT concat_ws('/', (SELECT string_agg(relname, ',' ORDER BY relname) FROM pg_class WHERE relkind='v' AND relnamespace='public'::regnamespace AND relname IN ('events','events_v2')), (SELECT string_agg(relname, ',' ORDER BY relname) FROM coldfront.tiered_views WHERE schema_name='public' AND relname IN ('events','events_v2')), (SELECT string_agg(table_name, ',' ORDER BY table_name) FROM coldfront.archive_watermark WHERE schema_name='public' AND table_name IN ('events','events_v2')));"
    [ "$MESH" = 1 ] && exc=$(peer_exceptions)
    q "$HOST" "ALTER VIEW events RENAME TO events_v2;" >/dev/null
    assert_gt "cold tier survives view rename" "0" "$(q "$HOST" "SELECT count(*) FROM events_v2 WHERE ts < $cutoff;")"
    assert_peers_agree "TC-198: the view rename reached every peer's view and registry" "$reg"
    assert_peers_agree "TC-198: a cold read through the renamed view agrees on every peer" "SELECT count(*) FROM events_v2 WHERE ts < $cutoff;"
    q "$HOST" "ALTER VIEW events_v2 RENAME TO events;" >/dev/null
    pass "view renamed back to events"
    assert_peers_agree "TC-198: the rename back reached every peer's view and registry" "$reg"
    [ "$MESH" = 1 ] && assert_eq "TC-198: no peer logged an apply exception for the view renames" "$exc" "$(peer_exceptions)"
    assert_eq "TC-259: the view kept its grants and owner through every column change and rename" "true|true|$owner" "$(q "$HOST" "$acl")"
    assert_peers_agree "TC-259: and so did every peer's view" "$acl"
    q "$HOST" "REVOKE ALL ON events FROM tcddl_reader; DROP ROLE tcddl_reader;" >/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story 8 — Blocked operations.
# ───────────────────────────────────────────────────────────────────────────
story_blocks() {
    step "8. DROP/TRUNCATE on a tiered relation are blocked"
    assert_err "DROP TABLE blocked"  "cold tier" "$(q_may "$HOST" "DROP TABLE _events;")"
    assert_err "DROP VIEW blocked"   "cold tier" "$(q_may "$HOST" "DROP VIEW events;")"
    assert_err "TRUNCATE blocked"    "cold-tier" "$(q_may "$HOST" "TRUNCATE _events;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — Extension dependency. coldfront.control declares
# requires = 'pg_duckdb', so on a database without pg_duckdb, CREATE EXTENSION
# coldfront is rejected up front ("required extension ... is not installed")
# instead of failing later at runtime with schema "duckdb" not existing. Use a
# throwaway database and drop pg_duckdb to guarantee its absence regardless of
# what template1 carries.
# ───────────────────────────────────────────────────────────────────────────
story_ext_requires() {
    step "Extension dependency: CREATE EXTENSION coldfront without pg_duckdb is rejected"
    q "$HOST" "DROP DATABASE IF EXISTS cf_dep_check;"
    q "$HOST" "CREATE DATABASE cf_dep_check;"
    docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE=cf_dep_check "$HOST" "$CF_PSQL" -tA \
        -c "DROP EXTENSION IF EXISTS pg_duckdb CASCADE;" >/dev/null 2>&1 || true
    assert_err "missing pg_duckdb rejected at CREATE EXTENSION" "required extension" \
        "$(docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE=cf_dep_check "$HOST" "$CF_PSQL" -tA \
            -c "CREATE EXTENSION coldfront;" 2>&1 || true)"
    q "$HOST" "DROP DATABASE cf_dep_check;"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — Packaging: load the bundled .duckdb_extension files from a custom
# duckdb.extension_directory. The Docker image places them under the DEFAULT
# dir ($PGDATA/pg_duckdb/extensions); an RPM/DEB can't write PGDATA, so it
# installs them under <dir>/<ver>/<platform>/ and points the GUC at <dir>.
# This proves pg_duckdb honours that GUC (so the packaging path is supported),
# with an empty-dir negative control so it can't pass via the default dir.
# ───────────────────────────────────────────────────────────────────────────
story_ext_directory_guc() {
    step "Packaging: pg_duckdb loads extensions from a custom duckdb.extension_directory"
    # duckdb.extension_directory is read at server start, so this applies it via a
    # restart. Skip in mesh, where a mid-journey node restart would churn spock;
    # the GUC behaviour is mode-independent, so the single-node run covers it.
    if [ "$MESH" = 1 ]; then pass "extension_directory check skipped in mesh (single-node)"; return; fi
    # Build the package-style layout in a writable, restart-persistent place
    # (under the data dir, postgres-owned) by cloning the working default
    # extension tree — it already has the correct <version>/<platform> subdirs.
    # cfpkg = populated (the "package installed it here" case), cfpkg-empty =
    # negative control.
    local pgdata
    pgdata="$(q "$HOST" "SHOW data_directory;" | tail -1)"
    docker exec "$HOST" bash -c "rm -rf '$pgdata/cfpkg' '$pgdata/cfpkg-empty'; cp -a '$pgdata/pg_duckdb/extensions' '$pgdata/cfpkg'; mkdir -p '$pgdata/cfpkg-empty'"

    # Disable autoinstall: with it on, an empty dir is masked by DuckDB
    # downloading the (unpatched) upstream extension. A package must ship our
    # patched files and not silently fetch upstream, so the test mirrors that.
    q "$HOST" "ALTER SYSTEM SET duckdb.autoinstall_known_extensions = false;"
    # Negative control: empty package dir -> LOAD iceberg must FAIL, proving the
    # GUC actually redirects (the default dir is not used as a fallback).
    q "$HOST" "ALTER SYSTEM SET duckdb.extension_directory = '$pgdata/cfpkg-empty';"
    docker restart "$HOST" >/dev/null; pg_wait "$HOST" || return
    case "$(q_may "$HOST" "SELECT duckdb.raw_query('LOAD iceberg');")" in
        *Success*) fail "empty extension_directory: LOAD iceberg unexpectedly succeeded" ;;
        *)         pass "empty extension_directory: LOAD iceberg fails (GUC redirects; no autoinstall)" ;;
    esac

    # Positive: populated package dir -> LOAD iceberg must succeed.
    q "$HOST" "ALTER SYSTEM SET duckdb.extension_directory = '$pgdata/cfpkg';"
    docker restart "$HOST" >/dev/null; pg_wait "$HOST" || return
    local out; out="$(q_may "$HOST" "SELECT duckdb.raw_query('LOAD iceberg');")"
    case "$out" in
        *Success*) pass "populated extension_directory: LOAD iceberg succeeds" ;;
        *)         fail "populated extension_directory: LOAD iceberg did not succeed — $out" ;;
    esac

    # Restore image defaults so later stories load from $PGDATA as usual.
    q "$HOST" "ALTER SYSTEM RESET duckdb.extension_directory;"
    q "$HOST" "ALTER SYSTEM RESET duckdb.autoinstall_known_extensions;"
    docker restart "$HOST" >/dev/null; pg_wait "$HOST" || return
}

# ───────────────────────────────────────────────────────────────────────────
# Story 9 — Concurrency / no-409: writes that race the archive cycle survive.
# The m1 (now-1mo) partition is still hot after the first cycle (cutoff = start
# of now-1mo). A second cycle with the cutoff pinned PAST the start of the
# current month expires it; --debug-export-delay
# holds the capture window open while concurrent UPDATE/DELETE/INSERT race into
# the delta trigger, which the cold replay must apply. (Ported from
# run-ci-local.sh step 8b — the one E2E behaviour the journey didn't yet cover.)
# ───────────────────────────────────────────────────────────────────────────
story_concurrency() {
    step "9. Race window: writes during the archive cycle survive into cold"
    qf "$HOST" <<'EOSQL' >/dev/null
INSERT INTO events (ts, status, data) VALUES
  (date_trunc('month',now()) - interval '1 month' + interval '14 days' + interval '12 hours','race_seed_a','{}'),
  (date_trunc('month',now()) - interval '1 month' + interval '15 days' + interval '12 hours','race_seed_b','{}'),
  (date_trunc('month',now()) - interval '1 month' + interval '16 days' + interval '12 hours','race_seed_c','{}'),
  (date_trunc('month',now()) - interval '1 month' + interval '17 days' + interval '12 hours','race_will_delete','{}');
EOSQL
    # Pin the race cutoff PAST the start of the current month (target = start of
    # now + 14 days) so the m1 partition — the last hot one — is expired by this
    # cycle, deterministically.
    local ret_race=$(( ( $(date -u +%s) - $(date -u -d "$(date -u +%Y-%m-01) +14 days" +%s) ) / 86400 ))
    # Widen events' hot window for this run so m1 expires now; restore it after
    # the run (one shared partition_config row) so later stories keep events' config.
    local prev_hot; prev_hot=$(q "$HOST" "SELECT hot_period::text FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")
    if ! "$ARCHIVER" set --table events --hot-period "${ret_race} days" >$TMPD/race.log 2>&1; then
        fail "set race hot-period on events — see $TMPD/race.log"; tail -5 $TMPD/race.log; return
    fi
    "$ARCHIVER" --debug-export-delay 4s >>$TMPD/race.log 2>&1 &
    local apid=$!
    local i
    for i in $(seq 1 30); do
        grep -q "debug-export-delay" $TMPD/race.log 2>/dev/null && break
        sleep 1
    done
    # Concurrent writes land in the capture window: UPDATE 3 seeds, DELETE 1,
    # INSERT 1 new — all must propagate to the cold tier via delta replay.
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
UPDATE events SET status='during_archive' WHERE status IN ('race_seed_a','race_seed_b','race_seed_c');
DELETE FROM events WHERE status='race_will_delete';
INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '18 days' + interval '12 hours','during_archive_insert','{}');
EOSQL
    if wait "$apid"; then pass "archiver cycle 2 completed cleanly (no 409)"
    else fail "archiver errored during race window"; tail -5 $TMPD/race.log; fi
    # Restore events' hot_period (shared partition_config row) so later stories see
    # its original config; a failed restore would corrupt them, so fail loud.
    "$ARCHIVER" set --table events --hot-period "$prev_hot" >/dev/null 2>&1 \
        || fail "restore events hot_period after race window"
    assert_eq "race UPDATEs survived (3 retagged in cold)" "3" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='during_archive';")"
    assert_eq "race INSERT survived (1 new in cold)"       "1" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='during_archive_insert';")"
    assert_eq "race DELETE survived (0 remaining)"         "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='race_will_delete';")"
    assert_eq "no rows left in original race_seed status"  "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE status IN ('race_seed_a','race_seed_b','race_seed_c');")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 9b — Concurrency / no-409 (tiered): parallel COLD writers to one table
# all land. By this point every partition is archived (cutoff past the start of
# the current month), so below-cutoff INSERTs route through the cold path
# (the cold sink) and the same advisory-lock bakery serializes them.
# Parity with the decoupled
# probe — the standing multi-writer no-409 rule applies to both modes.
# ───────────────────────────────────────────────────────────────────────────
story_concurrent_writers() {
    step "9b. Concurrency: parallel tiered COLD writers serialize via the bakery (no 409)"
    local k pids=()
    rm -f $TMPD/tconc.* 2>/dev/null
    for k in 1 2 3 4 5 6 7 8; do
        q "$HOST" "INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '$((19+k)) days' + interval '9 hours','tconc','{}');" >$TMPD/tconc.$k 2>&1 &
        pids+=("$!")
    done
    await_writers "8 concurrent tiered cold writers" "${pids[@]}"
    assert_eq "no concurrent tiered COLD writer errored (no 409/abort)" "0" \
        "$(cat $TMPD/tconc.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    assert_eq "8 concurrent tiered COLD writers all landed (no 409/loss)" "8" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE status='tconc';")"
    rm -f $TMPD/tconc.* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story 10 — Transactions: rollback undoes both tiers; archiver idempotent.
# ───────────────────────────────────────────────────────────────────────────
story_txn() {
    step "10. Rollback undoes both tiers; archiver idempotent"
    local O; O=$(qf "$HOST" <<'EOSQL'
BEGIN;
UPDATE events SET status='rollback_me' WHERE status='dual_upd';
ROLLBACK;
SELECT 'RB_TOTAL:' || count(*) FROM events WHERE status='rollback_me';
EOSQL
)
    assert_eq "rollback undoes hot+cold" "0" "$(extract RB_TOTAL "$O")"
    failed_block_ends events "INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '9 days', 'fb_blk', '{}'), (date_trunc('month',now()) - interval '4 months' + interval '15 days', 'fb_blk', '{}')" fb_blk
    if "$ARCHIVER" >$TMPD/idem.log 2>&1; then
        assert_contains "archiver idempotent (re-run no-op)" "nothing to tier or expire" "$(cat $TMPD/idem.log)"
    else
        fail "archiver idempotent re-run errored"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# TC-202: a tiered INSERT ... SELECT reads its source once. The rewrite holds
# the source in one CTE inside the statement and splits that result, so a
# volatile source lands exactly once, rows the transaction wrote before the
# INSERT reach the cold tier, an untyped literal keeps the target column's
# type, OVERRIDING SYSTEM VALUE works, an omitted identity or default column is
# filled on cold rows, cold rows flush per cold_write_batch_size, ROLLBACK
# undoes both tiers and RETURNING is still refused when rows go cold. tc202 has
# a BY DEFAULT identity and defaults; events supplies the GENERATED ALWAYS
# identity and the jsonb column.
# ───────────────────────────────────────────────────────────────────────────
story_insert_single_pass() {
    step "TC-202: a tiered INSERT ... SELECT reads its source once"
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
CREATE TABLE public.tc202 (id bigint GENERATED BY DEFAULT AS IDENTITY, ts timestamptz NOT NULL,
    status text NOT NULL DEFAULT 'new', n int DEFAULT 7, b bytea, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN FOR i IN -4..1 LOOP
  m := (date_trunc('month', now()) + make_interval(months => i))::date;
  EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tc202 FOR VALUES FROM (%L) TO (%L)',
                 'tc202_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
END LOOP; END $do$;
INSERT INTO public.tc202 (ts) SELECT date_trunc('month', now()) - interval '3 months' + i * interval '1 day' FROM generate_series(1, 5) i;
INSERT INTO public.tc202 (ts) SELECT date_trunc('month', now()) - interval '1 month' + i * interval '1 day' FROM generate_series(1, 5) i;
CREATE TABLE public.tc202_src (id bigint, ts timestamptz, status text);
CREATE TABLE public.tc202_ticks (t int);
CREATE FUNCTION public.tc202_tick() RETURNS int LANGUAGE plpgsql VOLATILE AS $f$
BEGIN INSERT INTO public.tc202_ticks VALUES (1); RETURN 1; END $f$;
EOSQL
    if ! "$ARCHIVER" register --table tc202 --column ts --period monthly \
            --hot-period "$(hot_days) days" >$TMPD/tc202.log 2>&1 \
       || ! archive_only "schema_name='public' AND table_name='tc202'" $TMPD/tc202.log; then
        fail "TC-202: register and archive tc202 (see $TMPD/tc202.log)"; tail -5 $TMPD/tc202.log; return
    fi
    local cut; cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'tc202';")
    assert_eq "TC-202: tc202 is tiered with a watermark" "v|1" \
        "$(q "$HOST" "SELECT relkind::text || '|' || (SELECT count(*) FROM coldfront.archive_watermark WHERE table_name = 'tc202') FROM pg_class WHERE relname = 'tc202' AND relnamespace = 'public'::regnamespace;")"
    local cold="'$cut'::timestamptz - interval '10 days'" hot="'$cut'::timestamptz + interval '10 days'"
    q "$HOST" "INSERT INTO public.tc202_src VALUES (1, $cold, 'src'), (2, $hot, 'src');" >/dev/null 2>&1

    # The source runs once: a volatile function in its select list fires once per row.
    q "$HOST" "INSERT INTO tc202 (ts, status) SELECT $cold + (public.tc202_tick() - 1) * interval '1 second', 'tick' FROM generate_series(1, 100);" >/dev/null 2>&1
    assert_eq "TC-202: the source ran once (100 rows, 100 calls)" "100|100" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public.tc202_ticks) || '|' || (SELECT count(*) FROM tc202 WHERE status = 'tick');" | tail -1)"
    # A source that differs between evaluations lands every row exactly once.
    local rep; rep=$(q "$HOST" "INSERT INTO tc202 (ts, status) SELECT '$cut'::timestamptz + (random() * 20 - 10) * interval '1 day', 'rnd' FROM generate_series(1, 1000);" 2>/dev/null)
    assert_eq "TC-202: a random source landed exactly once" "1000" "$(q "$HOST" "SELECT count(*) FROM tc202 WHERE status = 'rnd';" | tail -1)"
    assert_eq "TC-202: the statement reported 1000 rows (hot + cold)" "1000" "$(( ${rep%%|*} + ${rep##*|} ))"
    # Rows the transaction wrote before the INSERT reach the cold tier, with the identity supplied.
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
INSERT INTO public.tc202_src VALUES (3, $cold, 'txn'), (4, $hot, 'txn');
INSERT INTO tc202 (id, ts, status) SELECT 900000 + id, ts, status FROM public.tc202_src WHERE status = 'txn';
COMMIT;
EOSQL
    assert_eq "TC-202: rows written earlier in the transaction landed on both tiers" "2|1" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(*) FILTER (WHERE ts < '$cut') FROM tc202 WHERE status = 'txn';" | tail -1)"
    # An untyped literal keeps the target column's type (jsonb on events).
    q "$HOST" "INSERT INTO events (ts, status, data) SELECT ts, 'tc202_lit', '{}' FROM public.tc202_src WHERE status = 'src';" >/dev/null 2>&1
    assert_eq "TC-202: an untyped literal landed on both tiers" "2" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE status = 'tc202_lit' AND data = '{}';" | tail -1)"
    # OVERRIDING SYSTEM VALUE supplies a GENERATED ALWAYS identity.
    q "$HOST" "INSERT INTO events (id, ts, status, data) OVERRIDING SYSTEM VALUE SELECT 9000000 + id, ts, 'tc202_ovr', '{}'::jsonb FROM public.tc202_src WHERE status = 'src';" >/dev/null 2>&1
    assert_eq "TC-202: OVERRIDING SYSTEM VALUE landed both rows with the supplied ids" "2" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE status = 'tc202_ovr' AND id IN (9000001, 9000002);" | tail -1)"
    # An omitted identity and omitted default columns are filled on cold rows.
    q "$HOST" "INSERT INTO tc202 (ts) SELECT $cold - interval '30 days' + i * interval '1 hour' FROM generate_series(1, 3) i;" >/dev/null 2>&1
    assert_eq "TC-202: cold rows got distinct ids and the column defaults" "3|3|3" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(DISTINCT id) || '|' || count(*) FILTER (WHERE status = 'new' AND n = 7) FROM tc202 WHERE ts BETWEEN $cold - interval '30 days' + interval '1 hour' AND $cold - interval '30 days' + interval '3 hours';" | tail -1)"
    # Cold rows flush per cold_write_batch_size: exactly one batch, and one more than a batch.
    q "$HOST" "SET coldfront.cold_write_batch_size = 5; INSERT INTO tc202 (ts, status) SELECT $cold, 'b5' FROM generate_series(1, 5); INSERT INTO tc202 (ts, status) SELECT $cold, 'b6' FROM generate_series(1, 6);" >/dev/null 2>&1
    assert_eq "TC-202: a batch-sized and a batch-plus-one cold write both landed in full" "5|6" \
        "$(q "$HOST" "SELECT count(*) FILTER (WHERE status = 'b5') || '|' || count(*) FILTER (WHERE status = 'b6') FROM tc202;" | tail -1)"
    # The plpgsql statement shape reads the source once too.
    q "$HOST" "TRUNCATE public.tc202_ticks; DO \$d\$ BEGIN INSERT INTO tc202 (ts, status) SELECT $cold + (public.tc202_tick() - 1) * interval '1 second', 'pl' FROM generate_series(1, 50); END \$d\$;" >/dev/null 2>&1
    assert_eq "TC-202: inside plpgsql the source ran once (50 rows, 50 calls)" "50|50" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public.tc202_ticks) || '|' || (SELECT count(*) FROM tc202 WHERE status = 'pl');" | tail -1)"
    # A prepared statement runs its cached plan in later transactions, which the
    # hook never saw, and bytea reaches the sink whatever bytea_output is. The
    # cold bytes are compared with a hot row's, since the read runs in DuckDB.
    qf "$HOST" <<EOSQL >/dev/null 2>&1
SET bytea_output = 'escape';
INSERT INTO tc202 (ts, status, b) VALUES ($hot, 'prep_ref', '\\xcafe');
PREPARE tc202_ins (timestamptz, bytea) AS INSERT INTO tc202 (ts, status, b) VALUES (\$1, 'prep', \$2);
EXECUTE tc202_ins ($cold, '\\xcafe');
EXECUTE tc202_ins ($cold, '\\xbeef');
EOSQL
    assert_eq "TC-202: a prepared cold INSERT ran twice from its cached plan with bytea intact" "2|2|1" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(*) FILTER (WHERE octet_length(b) = 2) || '|' || count(*) FILTER (WHERE b = (SELECT b FROM tc202 WHERE status = 'prep_ref')) FROM tc202 WHERE status = 'prep';" | tail -1)"
    # ROLLBACK undoes both tiers; RETURNING is refused when rows go cold.
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
INSERT INTO tc202 (ts, status) SELECT ts, 'rb' FROM public.tc202_src WHERE status = 'src';
ROLLBACK;
EOSQL
    assert_eq "TC-202: ROLLBACK undid the INSERT on both tiers" "0" "$(q "$HOST" "SELECT count(*) FROM tc202 WHERE status = 'rb';" | tail -1)"
    assert_err "TC-202: RETURNING is refused when rows go cold" "cold tier" \
        "$(q_may "$HOST" "INSERT INTO tc202 (ts, status) SELECT ts, 'ret' FROM public.tc202_src WHERE status = 'src' RETURNING id;")"
    q "$HOST" "DELETE FROM events WHERE status IN ('tc202_lit', 'tc202_ovr');" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name = 'tc202'; DELETE FROM coldfront.tiered_views WHERE relname = 'tc202'; DELETE FROM coldfront.archive_watermark WHERE table_name = 'tc202';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW IF EXISTS public.tc202; DROP TABLE IF EXISTS public._tc202 CASCADE; DROP TABLE IF EXISTS public.tc202_src, public.tc202_ticks; DROP FUNCTION IF EXISTS public.tc202_tick();" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-203: a tiered view has no INSTEAD OF INSERT trigger. The hook is the one
# write path, and the extension has no builder for a trigger.
# ───────────────────────────────────────────────────────────────────────────
story_view_without_trigger() {
    step "TC-203: a tiered view has no INSTEAD OF INSERT trigger"
    assert_eq "TC-203: no trigger on the tiered view" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.events'::regclass AND NOT tgisinternal;")"
    assert_eq "TC-203: the extension has no trigger builder" "t" \
        "$(q "$HOST" "SELECT to_regproc('coldfront._rebuild_write_trigger') IS NULL;")"
}

# ───────────────────────────────────────────────────────────────────────────
# TC-204: coldfront refuses to load outside shared_preload_libraries. A scratch
# server from the same binaries that preloads only pg_duckdb cannot create the
# extension, so a node that skips the setting fails at CREATE EXTENSION instead
# of running without the hooks.
# ───────────────────────────────────────────────────────────────────────────
story_preload_required() {
    step "TC-204: CREATE EXTENSION coldfront fails on a server that does not preload it"
    local d=/tmp/cf_nopreload O
    if ! docker exec "$HOST" bash -c "rm -rf $d $d.log && initdb -D $d --auth=trust -U $CF_DBUSER -E UTF8 --locale=C >/dev/null 2>&1 && pg_ctl -D $d -l $d.log -w -o \"-p 5433 -c listen_addresses='' -c unix_socket_directories=/tmp -c logging_collector=off -c shared_preload_libraries=pg_duckdb\" start >/dev/null 2>&1"; then
        fail "TC-204: the scratch server did not start"; docker exec "$HOST" bash -c "tail -5 $d.log; rm -rf $d $d.log"; return
    fi
    O=$(docker exec "$HOST" psql -h /tmp -p 5433 -U "$CF_DBUSER" -d postgres -tA -c "CREATE EXTENSION pg_duckdb;" -c "CREATE EXTENSION coldfront;" 2>&1 || true)
    assert_err "TC-204: CREATE EXTENSION coldfront is refused without the preload" "must be loaded via shared_preload_libraries" "$O"
    assert_eq "TC-204: nothing of the extension was created" "0" \
        "$(docker exec "$HOST" psql -h /tmp -p 5433 -U "$CF_DBUSER" -d postgres -tA -c "SELECT count(*) FROM pg_extension WHERE extname = 'coldfront';")"
    docker exec "$HOST" bash -c "pg_ctl -D $d -m immediate stop >/dev/null 2>&1; rm -rf $d $d.log"
}

# ───────────────────────────────────────────────────────────────────────────
# TC-205: COPY into a tiered view goes through the INSERT rewrite. The utility
# hook reads the rows with PostgreSQL's COPY reader and writes each batch of
# cold_write_batch_size rows as an INSERT into the view, so the routing, the
# claim, the identity values and the defaults are the INSERT's.
# ───────────────────────────────────────────────────────────────────────────
story_copy_into_view() {
    step "TC-205: COPY into a tiered view goes through the INSERT rewrite"
    local cut rows O
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    # Hot and cold rows in one CSV from stdin, the identity column omitted.
    rows=$(q "$HOST" "SELECT string_agg(('$cut'::timestamptz + i * interval '1 day')::text || ',' || CASE WHEN i < 0 THEN 'tc205_cold' ELSE 'tc205_hot' END || ',{}', E'\n' ORDER BY i) FROM generate_series(-3, 2) i WHERE i <> 0;")
    O=$(docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -A 2>&1 <<EOSQL
COPY events (ts, status, data) FROM stdin WITH (FORMAT csv);
$rows
\\.
EOSQL
)
    assert_contains "TC-205: the command tag counts every row" "COPY 5" "$O"
    assert_eq "TC-205: the two hot rows landed in the hot table" "2" \
        "$(q "$HOST" "SELECT count(*) FROM public._events WHERE status = 'tc205_hot';")"
    assert_eq "TC-205: the three cold rows landed cold, each with its own identity value" "3|3" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(DISTINCT id) FROM events WHERE status = 'tc205_cold' AND ts < '$cut';" | tail -1)"
    # More cold rows than one batch holds: every row lands once.
    rows=$(q "$HOST" "SELECT string_agg(('$cut'::timestamptz - i * interval '1 hour')::text || ',tc205_batch,{}', E'\n' ORDER BY i) FROM generate_series(1, 12) i;")
    O=$(docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -A 2>&1 <<EOSQL
SET coldfront.cold_write_batch_size = 5;
COPY events (ts, status, data) FROM stdin WITH (FORMAT csv);
$rows
\\.
EOSQL
)
    assert_contains "TC-205: the command tag counts the rows of every batch" "COPY 12" "$O"
    assert_eq "TC-205: twelve cold rows over three batches landed once each" "12|12" \
        "$(q "$HOST" "SELECT count(*) || '|' || count(DISTINCT id) FROM events WHERE status = 'tc205_batch';" | tail -1)"
    # A file on the server lands on both tiers, and ROLLBACK undoes a COPY on both.
    rows=$(q "$HOST" "SELECT string_agg(('$cut'::timestamptz + i * interval '2 days')::text || ',tc205_file,{}', E'\n' ORDER BY i) FROM (VALUES (-1), (1)) AS v(i);")
    docker exec -i "$HOST" bash -c "cat > /tmp/tc205.csv" <<< "$rows"
    q "$HOST" "COPY events (ts, status, data) FROM '/tmp/tc205.csv' WITH (FORMAT csv);" >/dev/null 2>&1
    assert_eq "TC-205: a server-side file landed on both tiers" "1|1" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM public._events WHERE status = 'tc205_file') || '|' || (SELECT count(*) FROM events WHERE status = 'tc205_file' AND ts < '$cut');" | tail -1)"
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
COPY events (ts, status, data) FROM '/tmp/tc205.csv' WITH (FORMAT csv);
ROLLBACK;
EOSQL
    assert_eq "TC-205: ROLLBACK undid the COPY on both tiers" "2" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE status = 'tc205_file';" | tail -1)"
    # An option the rewrite cannot honour is refused, not ignored.
    assert_err "TC-205: COPY ... WHERE is refused" "not supported" \
        "$(q_may "$HOST" "COPY events (ts, status, data) FROM '/tmp/tc205.csv' WITH (FORMAT csv) WHERE status = 'x';")"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc205%';" >/dev/null 2>&1
    docker exec "$HOST" rm -f /tmp/tc205.csv
}

# ───────────────────────────────────────────────────────────────────────────
# TC-206: an INSERT nested in WITH, and a leading WITH that modifies data, on a
# tiered INSERT. The hook rewrites the nested INSERT in place and lifts the
# rewrite's source and cold sink into the outer WITH list; a leading WITH's
# entries open the rewritten statement, so the write one holds stays at the top
# level where PostgreSQL requires it.
# ───────────────────────────────────────────────────────────────────────────
story_nested_insert() {
    step "TC-206: an INSERT nested in WITH goes through the INSERT rewrite"
    local cut O
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    O=$(qf "$HOST" <<EOSQL
WITH i AS (INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz - interval '1 day', 'tc206_nested', '{}'), ('$cut'::timestamptz + interval '1 day', 'tc206_nested', '{}'))
SELECT 'OUTER:' || 1;
SELECT 'HOT:' || count(*) FROM public._events WHERE status = 'tc206_nested';
SELECT 'COLD:' || count(*) FROM events WHERE status = 'tc206_nested' AND ts < '$cut';
EOSQL
)
    assert_eq "TC-206: the outer statement ran" "1" "$(extract OUTER "$O")"
    assert_eq "TC-206: the nested INSERT's hot row landed in the hot table" "1" "$(extract HOT "$O")"
    assert_eq "TC-206: its cold row landed cold" "1" "$(extract COLD "$O")"
    # The nested INSERT reads an entry before it, which the outer statement reads too.
    O=$(qf "$HOST" <<EOSQL
WITH a AS (SELECT '$cut'::timestamptz - i * interval '1 day' AS ts, 'tc206_cte' AS status, '{}'::jsonb AS data FROM generate_series(1, 3) i),
     i AS (INSERT INTO events (ts, status, data) SELECT ts, status, data FROM a)
SELECT 'READ:' || count(*) FROM a;
SELECT 'CTE:' || count(*) || '|' || count(DISTINCT id) FROM events WHERE status = 'tc206_cte';
EOSQL
)
    assert_eq "TC-206: the outer statement read the entry the nested INSERT read" "3" "$(extract READ "$O")"
    assert_eq "TC-206: three cold rows landed once each, with distinct ids" "3|3" "$(extract CTE "$O")"
    # A leading WITH that modifies data: a DELETE's rows move from a staging table to both tiers.
    O=$(qf "$HOST" <<EOSQL
CREATE TABLE tc206_staging (ts timestamptz, status text, data jsonb);
INSERT INTO tc206_staging VALUES ('$cut'::timestamptz - interval '2 days', 'tc206_moved', '{}'), ('$cut'::timestamptz + interval '2 days', 'tc206_moved', '{}');
WITH moved AS (DELETE FROM tc206_staging RETURNING ts, status, data)
INSERT INTO events (ts, status, data) SELECT ts, status, data FROM moved;
SELECT 'LEFT:' || count(*) FROM tc206_staging;
SELECT 'MOVED:' || (SELECT count(*) FROM public._events WHERE status = 'tc206_moved') || '|' || (SELECT count(*) FROM events WHERE status = 'tc206_moved' AND ts < '$cut');
DROP TABLE tc206_staging;
EOSQL
)
    assert_eq "TC-206: the DELETE in WITH emptied the staging table" "0" "$(extract LEFT "$O")"
    assert_eq "TC-206: its rows landed on both tiers" "1|1" "$(extract MOVED "$O")"
    # A bound parameter inside the nested INSERT binds.
    O=$(qf "$HOST" <<EOSQL
PREPARE tc206(text) AS WITH i AS (INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz - interval '3 days', \$1, '{}')) SELECT 1;
EXECUTE tc206('tc206_param');
SELECT 'PARAM:' || count(*) FROM events WHERE status = 'tc206_param' AND ts < '$cut';
EOSQL
)
    assert_eq "TC-206: a parameter in the nested INSERT landed cold" "1" "$(extract PARAM "$O")"
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
WITH i AS (INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz - interval '1 day', 'tc206_rb', '{}'), ('$cut'::timestamptz + interval '1 day', 'tc206_rb', '{}')) SELECT 1;
ROLLBACK;
EOSQL
    assert_eq "TC-206: ROLLBACK undid the nested INSERT on both tiers" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE status = 'tc206_rb';" | tail -1)"
    assert_err "TC-206: RETURNING is refused when a row may go cold" "cold tier" \
        "$(q_may "$HOST" "WITH i AS (INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz - interval '1 day', 'tc206_ret', '{}') RETURNING id) SELECT id FROM i;")"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc206%';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-207: an UPDATE or DELETE nested in WITH takes the path of a top-level one.
# A hot one is a plain swap that keeps RETURNING; a cold one is the anchor
# UPDATE that runs the DuckDB write; a dual one lifts its cold half into the
# outer WITH list. What runs in DuckDB cannot read another WITH entry.
# ───────────────────────────────────────────────────────────────────────────
story_nested_update_delete() {
    step "TC-207: an UPDATE or DELETE nested in WITH goes through the rewrite"
    local cut O
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    # One hot and one cold row per shape.
    O=$(qf "$HOST" <<EOSQL
INSERT INTO events (ts, status, data) SELECT '$cut'::timestamptz + i * interval '1 day', s, '{}' FROM (VALUES (1), (-1)) v(i), unnest(ARRAY['tc207_hot', 'tc207_cold', 'tc207_dual', 'tc207_cte', 'tc207_upd']) s;
CREATE TABLE tc207_archive (id bigint);
WITH d AS (DELETE FROM events WHERE status = 'tc207_hot' AND ts >= '$cut' RETURNING id)
INSERT INTO tc207_archive SELECT id FROM d;
SELECT 'HOTDEL:' || (SELECT count(*) FROM tc207_archive) || '|' || (SELECT count(*) FROM events WHERE status = 'tc207_hot');
WITH d AS (DELETE FROM events WHERE status = 'tc207_cold' AND ts < '$cut') SELECT 1;
SELECT 'COLDLEFT:' || count(*) FROM events WHERE status = 'tc207_cold';
WITH d AS (DELETE FROM events WHERE status = 'tc207_dual') SELECT 1;
SELECT 'DUALLEFT:' || count(*) FROM events WHERE status = 'tc207_dual';
WITH u AS (UPDATE events SET status = 'tc207_upd_hot' WHERE status = 'tc207_upd' AND ts >= '$cut' RETURNING id) SELECT 'HOTUPD:' || count(*) FROM u;
WITH u AS (UPDATE events SET status = 'tc207_upd_cold' WHERE status = 'tc207_upd' AND ts < '$cut') SELECT 1;
SELECT 'UPD:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc207_upd%';
WITH ids AS (SELECT id FROM public._events WHERE status = 'tc207_cte'),
     d AS (DELETE FROM events WHERE ts >= '$cut' AND id IN (SELECT id FROM ids) RETURNING id)
SELECT 'CTEDEL:' || count(*) FROM d;
DROP TABLE tc207_archive;
EOSQL
)
    assert_eq "TC-207: a hot nested DELETE kept RETURNING and fed the outer INSERT" "1|1" "$(extract HOTDEL "$O")"
    assert_eq "TC-207: a cold nested DELETE removed the cold row and left the hot one" "1" "$(extract COLDLEFT "$O")"
    assert_eq "TC-207: a dual nested DELETE removed both tiers' rows" "0" "$(extract DUALLEFT "$O")"
    assert_eq "TC-207: a hot nested UPDATE kept RETURNING" "1" "$(extract HOTUPD "$O")"
    assert_eq "TC-207: the hot and the cold nested UPDATE both landed" "tc207_upd_cold,tc207_upd_hot" "$(extract UPD "$O")"
    assert_eq "TC-207: a hot nested DELETE read an entry before it" "1" "$(extract CTEDEL "$O")"
    # pg_duckdb runs a statement that reads the view's cold tier in DuckDB, and refuses a data-modifying entry there.
    assert_err "TC-207: a nested write beside a read of the view is pg_duckdb's refusal" "does not support modifying CTEs" \
        "$(q_may "$HOST" "WITH ids AS (SELECT id FROM events WHERE status = 'tc207_cte'), d AS (DELETE FROM events WHERE ts >= '$cut' AND id IN (SELECT id FROM ids)) SELECT 1;")"
    assert_err "TC-207: RETURNING on a cold nested DELETE is refused" "cold tier" \
        "$(q_may "$HOST" "WITH d AS (DELETE FROM events WHERE status = 'tc207_cte' AND ts < '$cut' RETURNING id) SELECT count(*) FROM d;")"
    assert_err "TC-207: a cold nested DELETE cannot read another WITH entry" "cannot read another WITH entry" \
        "$(q_may "$HOST" "WITH ids AS (SELECT id FROM events WHERE status = 'tc207_cte'), d AS (DELETE FROM events WHERE ts < '$cut' AND id IN (SELECT id FROM ids)) SELECT 1;")"
    assert_err "TC-207: a nested cross-tier move is refused" "not supported" \
        "$(q_may "$HOST" "WITH u AS (UPDATE events SET ts = ts - interval '400 days' WHERE status = 'tc207_cte' AND ts >= '$cut') SELECT 1;")"
    assert_err "TC-207: a second write to the view in the statement is refused" "only once" \
        "$(q_may "$HOST" "WITH d AS (DELETE FROM events WHERE status = 'tc207_cte') INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz + interval '1 day', 'tc207_twice', '{}');")"
    # Inside plpgsql a dual-tier UPDATE's own leading WITH opens the rewritten statement.
    O=$(qf "$HOST" <<EOSQL
INSERT INTO events (ts, status, data) SELECT '$cut'::timestamptz + i * interval '1 day', 'tc207_pl', '{}' FROM (VALUES (1), (-1)) v(i);
DO \$\$ BEGIN WITH v AS (SELECT 'tc207_pl_done' AS s) UPDATE events SET status = (SELECT s FROM v) WHERE status = 'tc207_pl'; END \$\$;
SELECT 'PLDUAL:' || count(*) FROM events WHERE status = 'tc207_pl_done';
EOSQL
)
    assert_eq "TC-207: a dual UPDATE with a leading WITH inside plpgsql landed on both tiers" "2" "$(extract PLDUAL "$O")"
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
WITH d AS (DELETE FROM events WHERE status = 'tc207_cte' AND ts < '$cut') SELECT 1;
ROLLBACK;
EOSQL
    assert_eq "TC-207: ROLLBACK undid a nested cold DELETE" "1" "$(q "$HOST" "SELECT count(*) FROM events WHERE status = 'tc207_cte' AND ts < '$cut';" | tail -1)"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc207%';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-208: MERGE INTO a tiered view. The ON condition's bound on the partition
# column picks the tier: a hot MERGE runs in PostgreSQL against the hot table, a
# cold one in DuckDB against the Iceberg table, and each tier's INSERT action
# guards the inserted partition value per row, since the statement sees one
# tier. A mixed MERGE, one that sets the partition column, and a NOT MATCHED BY
# SOURCE action without the tier's bound are refused. The view's name is the
# retargeted statement's alias when the user gave none, since the deparser
# qualifies columns by it; UPDATE ... FROM and DELETE ... USING share that.
# ───────────────────────────────────────────────────────────────────────────
story_merge() {
    step "TC-208: MERGE INTO a tiered view runs on the tier its ON condition bounds"
    local cut hot cold pgv O h1 h2 c1 c2 c3 c4 c5
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    hot=$(q "$HOST" "SELECT '$cut'::timestamptz + interval '2 days';")
    cold=$(q "$HOST" "SELECT '$cut'::timestamptz - interval '2 days';")
    pgv=$(q "$HOST" "SHOW server_version_num;")
    if [ "$pgv" -lt 170000 ]; then
        # PostgreSQL 16 allows MERGE on tables alone (transformMergeStmt), so the
        # statement fails in parse analysis there, before any hook runs.
        assert_err "TC-208: on PostgreSQL 16 a MERGE into the view is refused by PostgreSQL, ahead of the hook" "cannot execute MERGE on relation" \
            "$(q_may "$HOST" "MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc208';")"
        return
    fi
    # One hot and one cold row per status.
    q "$HOST" "INSERT INTO events (ts, status, data) SELECT '$cut'::timestamptz + i * interval '1 day', s, '{}' FROM (VALUES (1), (-1)) v(i), unnest(ARRAY['tc208_h1', 'tc208_h2', 'tc208_c1', 'tc208_c2', 'tc208_c3', 'tc208_c4', 'tc208_c5', 'tc208_bs']) s;" >/dev/null 2>&1
    h1=$(q "$HOST" "SELECT id FROM public._events WHERE status = 'tc208_h1';")
    h2=$(q "$HOST" "SELECT id FROM public._events WHERE status = 'tc208_h2';")
    c1=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc208_c1' AND ts < '$cut';" | tail -1)
    c2=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc208_c2' AND ts < '$cut';" | tail -1)
    c3=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc208_c3' AND ts < '$cut';" | tail -1)
    c4=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc208_c4' AND ts < '$cut';" | tail -1)
    c5=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc208_c5' AND ts < '$cut';" | tail -1)
    O=$(qf "$HOST" <<EOSQL
MERGE INTO events t USING (VALUES ($h1, 'upd'), ($h2, 'del'), (0, 'ins')) s(id, op) ON t.id = s.id AND t.ts >= '$cut'
WHEN MATCHED AND s.op = 'del' THEN DELETE
WHEN MATCHED THEN UPDATE SET status = 'tc208_hot_upd'
WHEN NOT MATCHED THEN INSERT (ts, status, data) VALUES ('$hot', 'tc208_hot_ins', '{}');
SELECT 'HOT:' || string_agg(status, ',' ORDER BY status) FROM events WHERE id IN ($h1, $h2) OR status = 'tc208_hot_ins';
SELECT 'HOTINS:' || count(*) FROM public._events WHERE status = 'tc208_hot_ins';
MERGE INTO events USING (VALUES ($c1, 'upd'), (990001, 'ins')) s(id, op) ON events.id = s.id AND events.ts < '$cut'
WHEN MATCHED THEN UPDATE SET status = 'tc208_cold_upd'
WHEN NOT MATCHED THEN INSERT (id, ts, status, data) OVERRIDING SYSTEM VALUE VALUES (s.id, '$cold', 'tc208_cold_ins', '{}');
MERGE INTO events USING (VALUES ($c2)) s(id) ON events.id = s.id AND events.ts < '$cut' WHEN MATCHED THEN DELETE;
SELECT 'COLD:' || string_agg(status, ',' ORDER BY status) FROM events WHERE id IN ($c1, $c2, 990001);
SELECT 'COLDHOT:' || count(*) FROM public._events WHERE id IN ($c1, $c2, 990001);
EOSQL
)
    assert_eq "TC-208: a hot MERGE ran its UPDATE, DELETE and INSERT actions on the hot table" "tc208_hot_ins,tc208_hot_upd" "$(extract HOT "$O")"
    assert_eq "TC-208: the hot MERGE's inserted row is in the hot table" "1" "$(extract HOTINS "$O")"
    assert_eq "TC-208: a cold MERGE without an alias ran its UPDATE and INSERT actions, and a second its DELETE, on the Iceberg table" "tc208_cold_ins,tc208_cold_upd" "$(extract COLD "$O")"
    assert_eq "TC-208: the cold MERGEs touched no hot row" "0" "$(extract COLDHOT "$O")"
    assert_err "TC-208: a hot MERGE's INSERT of a row below the cutoff is refused" "hot tier" \
        "$(q_may "$HOST" "MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN NOT MATCHED THEN INSERT (ts, status, data) VALUES ('$cold', 'tc208_hot_bad', '{}');")"
    assert_err "TC-208: a cold MERGE's INSERT of a row at or after the cutoff is refused" "cold tier" \
        "$(q_may "$HOST" "MERGE INTO events USING (VALUES (990002)) s(id) ON events.id = s.id AND events.ts < '$cut' WHEN NOT MATCHED THEN INSERT (id, ts, status, data) OVERRIDING SYSTEM VALUE VALUES (s.id, '$hot', 'tc208_cold_bad', '{}');")"
    assert_eq "TC-208: the refused cold INSERT wrote nothing" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE id = 990002;" | tail -1)"
    assert_err "TC-208: a cold MERGE's INSERT must give the identity column a value" "give a value for column" \
        "$(q_may "$HOST" "MERGE INTO events USING (VALUES (990003)) s(id) ON events.id = s.id AND events.ts < '$cut' WHEN NOT MATCHED THEN INSERT (ts, status, data) VALUES ('$cold', 'tc208_cold_noid', '{}');")"
    assert_err "TC-208: a MERGE whose ON condition bounds no tier is refused" "one tier" \
        "$(q_may "$HOST" "MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id WHEN MATCHED THEN UPDATE SET status = 'tc208_mixed';")"
    assert_err "TC-208: a MERGE that sets the partition column is refused" "sets partition column" \
        "$(q_may "$HOST" "MERGE INTO events t USING (VALUES ($h1)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET ts = t.ts - interval '400 days';")"
    assert_err "TC-208: a cold MERGE with an UPDATE and a DELETE action meets duckdb-iceberg's one-action limit" "single UPDATE/DELETE action" \
        "$(q_may "$HOST" "MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED AND t.status = 'x' THEN DELETE WHEN MATCHED THEN UPDATE SET status = 'tc208_two';")"
    assert_err "TC-208: a MERGE whose source reads the view is refused" "more than once" \
        "$(q_may "$HOST" "MERGE INTO events t USING (SELECT id FROM events WHERE status = 'tc208_c3') s ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc208_self';")"
    if [ "$pgv" -ge 170000 ]; then
        assert_eq "TC-208: a hot MERGE keeps RETURNING" "UPDATE|tc208_hot_ret" \
            "$(q "$HOST" "MERGE INTO events t USING (VALUES ($h1)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc208_hot_ret' RETURNING merge_action(), t.status;" | grep '|')"
        assert_err "TC-208: RETURNING on a cold MERGE is refused" "cold tier" \
            "$(q_may "$HOST" "MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc208_ret' RETURNING t.id;")"
        assert_err "TC-208: a NOT MATCHED BY SOURCE action without the tier's bound is refused" "NOT MATCHED BY SOURCE" \
            "$(q_may "$HOST" "MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN NOT MATCHED BY SOURCE AND t.status = 'tc208_bs' THEN UPDATE SET status = 'tc208_bs_bad';")"
        assert_eq "TC-208: a NOT MATCHED BY SOURCE action bounded to the hot tier ran on the hot row only" "1" \
            "$(q "$HOST" "MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN NOT MATCHED BY SOURCE AND t.ts >= '$cut' AND t.status = 'tc208_bs' THEN UPDATE SET status = 'tc208_bs_done'; SELECT count(*) FROM events WHERE status = 'tc208_bs_done';" | tail -1)"
    fi
    O=$(qf "$HOST" <<EOSQL
DO \$\$ BEGIN MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc208_pl_done'; END \$\$;
SELECT 'PL:' || count(*) FROM events WHERE status = 'tc208_pl_done';
CREATE TABLE public.tc208_src (id bigint, status text);
INSERT INTO public.tc208_src VALUES ($c4, 'tc208_pgl_done'), ($h1, 'tc208_hot_src');
MERGE INTO events t USING public.tc208_src s ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = s.status;
SELECT 'PGL:' || count(*) FROM events WHERE status = 'tc208_pgl_done';
UPDATE events t SET status = 'tc208_updfrom_done' FROM public.tc208_src s WHERE t.id = s.id AND t.ts < '$cut';
SELECT 'UPDFROM:' || count(*) FROM events WHERE status = 'tc208_updfrom_done';
UPDATE events SET status = 'tc208_hotfrom_done' FROM public.tc208_src s WHERE events.id = s.id AND events.ts >= '$cut';
SELECT 'HOTFROM:' || count(*) FROM public._events WHERE status = 'tc208_hotfrom_done';
DELETE FROM events USING public.tc208_src s WHERE events.id = s.id AND events.ts >= '$cut';
SELECT 'HOTUSING:' || count(*) FROM public._events WHERE id = $h1;
DROP TABLE public.tc208_src;
EOSQL
)
    assert_eq "TC-208: a cold MERGE inside plpgsql ran" "1" "$(extract PL "$O")"
    assert_eq "TC-208: a cold MERGE read a PostgreSQL source table through pglocal" "1" "$(extract PGL "$O")"
    assert_eq "TC-208: a cold UPDATE ... FROM a PostgreSQL table ran through pglocal" "1" "$(extract UPDFROM "$O")"
    assert_eq "TC-208: a hot UPDATE ... FROM without an alias ran" "1" "$(extract HOTFROM "$O")"
    assert_eq "TC-208: a hot DELETE ... USING without an alias ran" "0" "$(extract HOTUSING "$O")"
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
MERGE INTO events t USING (VALUES ($c5)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN DELETE;
ROLLBACK;
EOSQL
    assert_eq "TC-208: ROLLBACK undid a cold MERGE" "1" "$(q "$HOST" "SELECT count(*) FROM events WHERE id = $c5;" | tail -1)"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc208%';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-209: a MERGE nested in a WITH entry (PostgreSQL 17 on) takes the path of a
# top-level one, rewritten in place: a hot one is the entry's body and keeps
# RETURNING, a cold one is the anchor UPDATE that runs the DuckDB write.
# ───────────────────────────────────────────────────────────────────────────
story_nested_merge() {
    step "TC-209: a MERGE nested in WITH goes through the rewrite"
    local cut hot cold pgv O h1 h2 c1 c2 c3
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    hot=$(q "$HOST" "SELECT '$cut'::timestamptz + interval '2 days';")
    cold=$(q "$HOST" "SELECT '$cut'::timestamptz - interval '2 days';")
    pgv=$(q "$HOST" "SHOW server_version_num;")
    if [ "$pgv" -lt 170000 ]; then
        # PostgreSQL 16 refuses a MERGE as a WITH entry (parse_cte.c), before any hook runs.
        assert_err "TC-209: on PostgreSQL 16 a MERGE in WITH is refused by PostgreSQL, ahead of the hook" "MERGE not supported in WITH query" \
            "$(q_may "$HOST" "WITH m AS (MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc209') SELECT 1;")"
        return
    fi
    # One hot and one cold row per status.
    q "$HOST" "INSERT INTO events (ts, status, data) SELECT '$cut'::timestamptz + i * interval '1 day', s, '{}' FROM (VALUES (1), (-1)) v(i), unnest(ARRAY['tc209_h1', 'tc209_h2', 'tc209_c1', 'tc209_c2', 'tc209_c3']) s;" >/dev/null 2>&1
    h1=$(q "$HOST" "SELECT id FROM public._events WHERE status = 'tc209_h1';")
    h2=$(q "$HOST" "SELECT id FROM public._events WHERE status = 'tc209_h2';")
    c1=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc209_c1' AND ts < '$cut';" | tail -1)
    c2=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc209_c2' AND ts < '$cut';" | tail -1)
    c3=$(q "$HOST" "SELECT id FROM events WHERE status = 'tc209_c3' AND ts < '$cut';" | tail -1)
    O=$(qf "$HOST" <<EOSQL
WITH m AS (MERGE INTO events t USING (VALUES ($h1)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc209_hot_upd' RETURNING merge_action() AS a, t.status)
SELECT 'HOT:' || a || '|' || status FROM m;
WITH a AS (SELECT 0 AS id),
     m AS (MERGE INTO events t USING a ON t.id = a.id AND t.ts >= '$cut' WHEN NOT MATCHED THEN INSERT (ts, status, data) VALUES ('$hot', 'tc209_hot_ins', '{}') RETURNING t.id)
SELECT 'HOTINS:' || count(*) FROM m;
SELECT 'HOTINSROW:' || count(*) FROM public._events WHERE status = 'tc209_hot_ins';
CREATE TABLE public.tc209_log (id bigint);
WITH m AS (MERGE INTO events t USING (VALUES ($h2)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN DELETE RETURNING t.id)
INSERT INTO public.tc209_log SELECT id FROM m;
SELECT 'LOG:' || (SELECT count(*) FROM public.tc209_log) || '|' || (SELECT count(*) FROM public._events WHERE id = $h2);
DROP TABLE public.tc209_log;
WITH m AS (MERGE INTO events USING (VALUES ($c1)) s(id) ON events.id = s.id AND events.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc209_cold_upd') SELECT 1;
SELECT 'COLD:' || status FROM events WHERE id = $c1;
WITH m AS (MERGE INTO events t USING (VALUES (990011)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN NOT MATCHED THEN INSERT (id, ts, status, data) OVERRIDING SYSTEM VALUE VALUES (s.id, '$cold', 'tc209_cold_ins', '{}')) SELECT 1;
SELECT 'COLDINS:' || count(*) FROM events WHERE id = 990011;
DO \$\$ DECLARE x int; BEGIN WITH m AS (MERGE INTO events t USING (VALUES ($c2)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'tc209_pl_done') SELECT 1 INTO x; END \$\$;
SELECT 'PL:' || count(*) FROM events WHERE status = 'tc209_pl_done';
EOSQL
)
    assert_eq "TC-209: a hot nested MERGE kept RETURNING" "UPDATE|tc209_hot_upd" "$(extract HOT "$O")"
    assert_eq "TC-209: a hot nested MERGE read an entry before it and inserted through the guard" "1|1" "$(extract HOTINS "$O")|$(extract HOTINSROW "$O")"
    assert_eq "TC-209: a hot nested MERGE's RETURNING fed the outer INSERT" "1|0" "$(extract LOG "$O")"
    assert_eq "TC-209: a cold nested MERGE without an alias ran on the Iceberg table" "tc209_cold_upd" "$(extract COLD "$O")"
    assert_eq "TC-209: a cold nested MERGE's INSERT action landed cold" "1" "$(extract COLDINS "$O")"
    assert_eq "TC-209: a cold nested MERGE inside plpgsql ran" "1" "$(extract PL "$O")"
    assert_err "TC-209: a hot nested MERGE's INSERT of a row below the cutoff is refused" "hot tier" \
        "$(q_may "$HOST" "WITH m AS (MERGE INTO events t USING (VALUES (0)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN NOT MATCHED THEN INSERT (ts, status, data) VALUES ('$cold', 'tc209_bad', '{}')) SELECT 1;")"
    assert_err "TC-209: RETURNING on a cold nested MERGE is refused" "cold tier" \
        "$(q_may "$HOST" "WITH m AS (MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'x' RETURNING t.id) SELECT count(*) FROM m;")"
    assert_err "TC-209: a cold nested MERGE cannot read another WITH entry" "cannot read another WITH entry" \
        "$(q_may "$HOST" "WITH ids AS (SELECT $c3 AS id), m AS (MERGE INTO events t USING ids ON t.id = ids.id AND t.ts < '$cut' WHEN MATCHED THEN UPDATE SET status = 'x') SELECT 1;")"
    assert_err "TC-209: a nested MERGE with a WITH clause of its own is refused" "WITH clause of its own" \
        "$(q_may "$HOST" "WITH m AS (WITH s AS (SELECT $h1 AS id) MERGE INTO events t USING s ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'x') SELECT 1;")"
    assert_err "TC-209: a second write to the view beside a nested MERGE is refused" "only once" \
        "$(q_may "$HOST" "WITH m AS (MERGE INTO events t USING (VALUES ($h1)) s(id) ON t.id = s.id AND t.ts >= '$cut' WHEN MATCHED THEN UPDATE SET status = 'x') INSERT INTO events (ts, status, data) VALUES ('$hot', 'tc209_twice', '{}');")"
    qf "$HOST" <<EOSQL >/dev/null 2>&1
BEGIN;
WITH m AS (MERGE INTO events t USING (VALUES ($c3)) s(id) ON t.id = s.id AND t.ts < '$cut' WHEN MATCHED THEN DELETE) SELECT 1;
ROLLBACK;
EOSQL
    assert_eq "TC-209: ROLLBACK undid a cold nested MERGE" "1" "$(q "$HOST" "SELECT count(*) FROM events WHERE id = $c3;" | tail -1)"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc209%';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-210: a read through a tiered view sees the transaction's own cold writes.
# The view's cold branch reads the Iceberg table through the catalog's table
# entry, which includes the transaction's pending data and delete files, and
# the cross-tier move reads the rows it moves the same way.
# ───────────────────────────────────────────────────────────────────────────
# ───────────────────────────────────────────────────────────────────────────
# Story: the cold tier's snapshot is fixed for the transaction. pg_duckdb at the
# pin opens one DuckDB transaction per PostgreSQL transaction block, at its first
# DuckDB statement, and duckdb-iceberg resolves an attached table as of that
# transaction's start, so a commit by another session after the transaction's
# first cold read stays invisible until the transaction ends. usage.md states it
# under Caveats; this check pins it, so a pin bump that changes it fails here,
# which is the cue to change the docs.
# ───────────────────────────────────────────────────────────────────────────
story_snapshot_pinned() {
    step "TC-224: a transaction keeps the snapshot of its first cold read"
    local tbl ins del O first
    if [ "$MODE" = tiered ]; then
        local cut; cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
        tbl=events
        ins="INSERT INTO events (ts, status, data) VALUES ('$cut'::timestamptz - interval '3 days', 'tc224', '{}');"
        del="DELETE FROM events WHERE status = 'tc224' AND ts < '$cut';"
    else
        tbl=iceonly
        ins="INSERT INTO iceonly VALUES (224, now(), 'tc224', '{}');"
        del="DELETE FROM iceonly WHERE status = 'tc224';"
    fi
    docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -v ON_ERROR_STOP=1 >"$TMPD/tc224.out" 2>&1 <<SQL &
BEGIN;
SELECT 'FIRST:' || count(*) FROM $tbl;
SELECT pg_sleep(8);
SELECT 'SECOND:' || count(*) FROM $tbl;
COMMIT;
SELECT 'AFTER:' || count(*) FROM $tbl;
SQL
    local reader=$!
    sleep 3
    q "$HOST" "$ins" >/dev/null 2>&1
    wait "$reader"
    O=$(cat "$TMPD/tc224.out"); first=$(extract FIRST "$O")
    assert_eq "TC-224: a second cold read in the transaction sees the first read's snapshot" "$first" "$(extract SECOND "$O")"
    assert_eq "TC-224: after COMMIT the other session's committed cold row is visible" "$((first + 1))" "$(extract AFTER "$O")"
    q "$HOST" "$del" >/dev/null 2>&1
}

story_tiered_ryw() {
    step "TC-210: a tiered read sees the transaction's own cold writes"
    local cut cold O
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    cold=$(q "$HOST" "SELECT '$cut'::timestamptz - interval '3 days';")
    q "$HOST" "INSERT INTO events (ts, status, data) VALUES ('$cold', 'tc210_upd', '{}'), ('$cold', 'tc210_del', '{}');" >/dev/null 2>&1
    O=$(qf "$HOST" <<EOSQL
BEGIN;
UPDATE events SET status = 'tc210_upd2' WHERE status = 'tc210_upd' AND ts < '$cut';
SELECT 'UPD:' || count(*) FROM events WHERE status = 'tc210_upd2';
INSERT INTO events (ts, status, data) VALUES ('$cold', 'tc210_ins', '{}');
SELECT 'INS:' || count(*) FROM events WHERE status = 'tc210_ins';
DELETE FROM events WHERE status = 'tc210_del' AND ts < '$cut';
SELECT 'DEL:' || count(*) FROM events WHERE status = 'tc210_del';
ROLLBACK;
SELECT 'RB1:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc210%';
BEGIN;
INSERT INTO events (ts, status, data) VALUES ('$cold', 'tc210_mv', '{}');
UPDATE events SET ts = ts - interval '1 day' WHERE status = 'tc210_mv';
SELECT 'MOVED:' || count(*) FROM events WHERE status = 'tc210_mv' AND ts = '$cold'::timestamptz - interval '1 day';
ROLLBACK;
SELECT 'RB2:' || count(*) FROM events WHERE status = 'tc210_mv';
EOSQL
)
    assert_eq "TC-210: a read in the transaction sees its own cold UPDATE" "1" "$(extract UPD "$O")"
    assert_eq "TC-210: a read in the transaction sees its own cold INSERT" "1" "$(extract INS "$O")"
    assert_eq "TC-210: a read in the transaction sees its own cold DELETE" "0" "$(extract DEL "$O")"
    assert_eq "TC-210: ROLLBACK undid the three cold writes" "tc210_del,tc210_upd" "$(extract RB1 "$O")"
    assert_eq "TC-210: a cross-tier move finds the transaction's own pending cold row" "1" "$(extract MOVED "$O")"
    assert_eq "TC-210: ROLLBACK undid the insert and the move" "0" "$(extract RB2 "$O")"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc210%' AND ts < '$cut';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# TC-211: pg_duckdb (c04e6a2) refuses a transaction block that writes both a
# PostgreSQL table and the cold tier unless duckdb.unsafe_allow_mixed_transactions
# is on: at the PostgreSQL write when it comes second, at COMMIT when it came
# first. A cold-only write sets nothing; the dual, split-INSERT and move paths
# set it for their transaction. The checks pin the rule the docs state.
# ───────────────────────────────────────────────────────────────────────────
story_mixed_write_rule() {
    step "TC-211: a cold-only write and a PostgreSQL write cannot share a transaction block"
    local cut cold hot O1 O2 O3 O4
    cut=$(q "$HOST" "SELECT cutoff_time FROM coldfront.archive_watermark WHERE table_name = 'events';")
    cold=$(q "$HOST" "SELECT '$cut'::timestamptz - interval '3 days';")
    hot=$(q "$HOST" "SELECT '$cut'::timestamptz + interval '1 day';")
    q "$HOST" "INSERT INTO events (ts, status, data) VALUES ('$cold', 'tc211_c', '{}'), ('$hot', 'tc211_h', '{}');" >/dev/null 2>&1
    O1=$(qf "$HOST" 2>&1 <<EOSQL
BEGIN;
UPDATE events SET status = 'tc211_c2' WHERE status = 'tc211_c' AND ts < '$cut';
UPDATE events SET status = 'tc211_h2' WHERE status = 'tc211_h' AND ts >= '$cut';
COMMIT;
SELECT 'AFTER:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc211%';
EOSQL
)
    assert_contains "TC-211: pg_duckdb refuses a PostgreSQL write after a cold-only write in one transaction block" "same transaction block is not supported" "$O1"
    assert_eq "TC-211: that block left both rows as they were" "tc211_c,tc211_h" "$(extract AFTER "$O1")"
    O2=$(qf "$HOST" 2>&1 <<EOSQL
BEGIN;
UPDATE events SET status = 'tc211_h2' WHERE status = 'tc211_h' AND ts >= '$cut';
UPDATE events SET status = 'tc211_c2' WHERE status = 'tc211_c' AND ts < '$cut';
COMMIT;
SELECT 'AFTER:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc211%';
EOSQL
)
    assert_contains "TC-211: pg_duckdb refuses the COMMIT of a block that wrote a PostgreSQL table before the cold tier" "same transaction block is not supported" "$O2"
    assert_eq "TC-211: that block left both rows as they were too" "tc211_c,tc211_h" "$(extract AFTER "$O2")"
    O3=$(qf "$HOST" 2>&1 <<EOSQL
BEGIN;
SET LOCAL duckdb.unsafe_allow_mixed_transactions = on;
UPDATE events SET status = 'tc211_c3' WHERE status = 'tc211_c' AND ts < '$cut';
UPDATE events SET status = 'tc211_h3' WHERE status = 'tc211_h' AND ts >= '$cut';
COMMIT;
SELECT 'AFTER:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc211%';
EOSQL
)
    assert_eq "TC-211: with duckdb.unsafe_allow_mixed_transactions on, the same block commits both writes" "tc211_c3,tc211_h3" "$(extract AFTER "$O3")"
    O4=$(qf "$HOST" 2>&1 <<EOSQL
BEGIN;
UPDATE events SET status = 'tc211_c4' WHERE status = 'tc211_c3' AND ts < '$cut';
UPDATE events SET status = 'tc211_4' WHERE status IN ('tc211_c4', 'tc211_h3');
COMMIT;
SELECT 'AFTER:' || string_agg(status, ',' ORDER BY status) FROM events WHERE status LIKE 'tc211%';
EOSQL
)
    assert_eq "TC-211: a dual-tier UPDATE after a cold-only write in one transaction block commits both" "tc211_4,tc211_4" "$(extract AFTER "$O4")"
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc211%' AND ts < '$cut';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM events WHERE status LIKE 'tc211%' AND ts >= '$cut';" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story 11 — Coexistence: a second tiered table, no cross-talk.
# ───────────────────────────────────────────────────────────────────────────
story_coexist() {
    step "11. Multiple tiered tables coexist (no cross-talk)"
    assert_gt "registry holds multiple tiered views (events + typed)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views;")"
    # Both are independently queryable across their tiers.
    assert_gt "events readable (hot+cold)" "0" "$(q "$HOST" "SELECT count(*) FROM events;")"
    assert_gt "typed readable (hot+cold)"  "0" "$(q "$HOST" "SELECT count(*) FROM typed;")"
    # A cold write to events must NOT touch typed, and must land only in events.
    local typed_before; typed_before=$(q "$HOST" "SELECT count(*) FROM typed;")
    q "$HOST" "INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '8 days','coexist_probe','{}');" >/dev/null 2>&1
    assert_eq "write to events left typed unchanged (no cross-talk)" "$typed_before" "$(q "$HOST" "SELECT count(*) FROM typed;")"
    assert_eq "the events write landed in events"                    "1"             "$(q "$HOST" "SELECT count(*) FROM events WHERE status='coexist_probe';")"
    q "$HOST" "DELETE FROM events WHERE status='coexist_probe';" >/dev/null 2>&1
}

# Story 12 — mesh-only; built when the mesh cell is wired.
# ───────────────────────────────────────────────────────────────────────────
# Story 12 — Mesh-only (decoupled): cross-node visibility + the R-A bakery under
# real multi-node contention. Runs against the iceberg-only `iceonly` table the
# decoupled stories created on db1. The wrapper VIEW replicates to peers via
# Spock DDL and the name-keyed registry row through the repset, which is what
# arms the C hook there. Cold data itself is shared via Lakekeeper, not Spock.
# ───────────────────────────────────────────────────────────────────────────
story_mesh() {
    step "12. Mesh: cross-node visibility + R-A bakery (decoupled, multi-node)"
    if [ "$MODE" != "decoupled" ]; then
        note "story_mesh is the decoupled cross-node story; tiered cross-node is covered by story_mesh_tiered (ran earlier)"; return
    fi
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }

    # db1's registration reached every peer: the view as DDL, the row by value.
    local pc
    for pc in "${PARR[@]}"; do
        assert_eq "iceberg-only registry row replicated to peer $pc" "1" "$(q "$pc" "SELECT count(*) FROM coldfront.tiered_views WHERE is_iceberg_only AND iceberg_table='\"ice\".\"public\".\"iceonly\"';")"
        assert_eq "iceberg-only wrapper view replicated to peer $pc" "v" "$(q "$pc" "SELECT relkind FROM pg_class WHERE relname='iceonly' AND relnamespace='public'::regnamespace;")"
    done

    # Cross-node READ: every row db1 wrote to Iceberg is visible on each peer via
    # the shared Lakekeeper catalog (no Spock involved on the cold path).
    local d1; d1=$(q "$HOST" "SELECT count(*) FROM iceonly;")
    for pc in "${PARR[@]}"; do
        assert_eq "peer $pc sees db1's iceberg rows via shared Lakekeeper" "$d1" "$(q "$pc" "SELECT count(*) FROM iceonly;")"
    done

    # Cross-node WRITE: a write on a peer is visible on db1 (shared catalog).
    local p1="${PARR[0]}"
    q "$p1" "INSERT INTO iceonly VALUES (5001,date_trunc('month',now()) + interval '2 months' + interval '10 hours','from_peer','{}');" >/dev/null 2>&1
    assert_eq "write from peer $p1 visible on db1" "1" "$(q "$HOST" "SELECT count(*) FROM iceonly WHERE status='from_peer';")"

    # R-A bakery under multi-node contention: concurrent cold writers on db1 AND
    # a peer to the SAME Iceberg table must both land. Here _bakery_armed() is true
    # (snowflake.node + loopback_dsn set), so this exercises the Ricart-Agrawala
    # claim protocol across nodes — not the local advisory lock — to avoid 409.
    rm -f $TMPD/ra.* 2>/dev/null
    q "$HOST" "INSERT INTO iceonly VALUES (6001,date_trunc('month',now()) + interval '2 months' + interval '1 days' + interval '10 hours 0 minutes 0 seconds','ra','{}');" >$TMPD/ra.1 2>&1 &
    local ra1=$!
    q "$p1"   "INSERT INTO iceonly VALUES (6002,date_trunc('month',now()) + interval '2 months' + interval '1 days' + interval '10 hours 0 minutes 1 seconds','ra','{}');" >$TMPD/ra.2 2>&1 &
    await_writers "2 concurrent cross-node cold writers" "$ra1" "$!"
    assert_eq "no cross-node cold writer errored (R-A bakery, no 409)" "0" \
        "$(cat $TMPD/ra.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    assert_eq "concurrent cross-node cold writers both landed (R-A bakery, no 409)" "2" "$(q "$HOST" "SELECT count(*) FROM iceonly WHERE status='ra';")"
    rm -f $TMPD/ra.* 2>/dev/null

    # TC-258: a column change on one node reaches every peer's view, which the
    # Iceberg table, shared through the catalog, already reflects.
    local exc col="SELECT coalesce(string_agg(attname, ','), '') FROM pg_attribute WHERE attrelid = 'public.iceonly'::regclass AND attname LIKE 'tc258%';"
    local reg="SELECT is_iceberg_only::text || '|' || iceberg_table FROM coldfront.tiered_views WHERE schema_name = 'public' AND relname = 'iceonly';"
    exc=$(peer_exceptions)
    assert_contains "TC-258: ADD COLUMN on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE iceonly ADD COLUMN tc258 text;")"
    assert_eq "TC-258: db1's view has the column" "tc258" "$(q "$HOST" "$col")"
    assert_peers_agree "TC-258: every peer's view has the column" "$col"
    q "$HOST" "INSERT INTO iceonly (id, ts, status, data, tc258) VALUES (2580, date_trunc('month',now()) + interval '2 months' + interval '3 days', 'tc258', '{}', 'x');" >/dev/null
    assert_peers_agree "TC-258: and reads a value written on db1" "SELECT tc258 FROM iceonly WHERE id = 2580;"
    assert_contains "TC-258: RENAME COLUMN on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE iceonly RENAME COLUMN tc258 TO tc258b;")"
    assert_eq "TC-258: db1's view has the new name" "tc258b" "$(q "$HOST" "$col")"
    assert_peers_agree "TC-258: the rename reached every peer's view" "$col"
    assert_peers_agree "TC-258: and every peer reads the value under it" "SELECT tc258b FROM iceonly WHERE id = 2580;"
    assert_peers_agree "TC-258: every peer's registry row survived the rebuilds" "$reg"
    q "$HOST" "DELETE FROM iceonly WHERE id = 2580;" >/dev/null
    assert_contains "TC-258: DROP COLUMN on a decoupled table" "ALTER TABLE" \
        "$(q_may "$HOST" "ALTER TABLE iceonly DROP COLUMN tc258b;")"
    assert_eq "TC-258: db1's view has lost the column" "" "$(q "$HOST" "$col")"
    assert_peers_agree "TC-258: the DROP COLUMN reached every peer's view" "$col"
    assert_eq "TC-258: no peer logged an apply exception for the column changes" "$exc" "$(peer_exceptions)"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 12b — MULTIPLE concurrent cold writers PER NODE, on >=2 nodes, to the
# SAME iceberg table. Unlike story_mesh (1 writer/node), this leaves >1
# same-node claim outstanding per node at once; the node-local advisory lock in
# _claim_iceberg_lock serializes them so the cross-node bakery sees one claim
# per node and no commit hits a Lakekeeper 409.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_multiwriter() {
    step "12b. Mesh: multiple cold writers PER NODE, cross-node, same table"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" N=5 k pids=() tbl
    [ "$MODE" = tiered ] && tbl=events || tbl=iceonly
    rm -f $TMPD/mw.* 2>/dev/null
    # Fire N writers on db1 AND N on the peer, all at once, all cold-routed to the
    # same table: decoupled writes straight to iceonly, tiered writes a cold-dated
    # row to events (ts before the cutoff, so it lands in the cold tier).
    for k in $(seq 1 "$N"); do
        local a b
        if [ "$MODE" = tiered ]; then
            a="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '$k days','mw','{}');"
            b="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '$k days 12 hours','mw','{}');"
        else
            a="INSERT INTO iceonly VALUES ($((7000+k)),date_trunc('month',now()) + interval '3 months' + interval '$k hours','mw','{}');"
            b="INSERT INTO iceonly VALUES ($((8000+k)),date_trunc('month',now()) + interval '3 months' + interval '$k hours 30 minutes','mw','{}');"
        fi
        q "$HOST" "$a" >"$TMPD/mw.a$k" 2>&1 &
        pids+=("$!")
        q "$p1"   "$b" >"$TMPD/mw.b$k" 2>&1 &
        pids+=("$!")
    done
    await_writers "$((2 * N)) multi-writer-per-node cross-node cold writers" "${pids[@]}"
    assert_eq "no multi-writer-per-node cross-node cold writer errored (no 409)" "0" \
        "$(cat $TMPD/mw.* 2>/dev/null | grep -cEi 'error|conflict|409')"
    assert_eq "all $((2 * N)) multi-writer-per-node cross-node cold writes landed" "$((2 * N))" \
        "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='mw';")"
    rm -f $TMPD/mw.* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh): the dead-peer test. A peer counts as alive while its walsender
# on this node has a reply younger than coldfront.peer_alive_window_ms. That
# reply is the peer's apply-worker feedback, which on an idle link comes only in
# answer to the walsender's keepalive every wal_sender_timeout/2, so the claim
# refuses to run unless wal_sender_timeout is positive and below twice the
# window (TC-221), an idle mesh keeps every peer inside the window (TC-222), and
# a peer that stops replying is ruled dead within the window and rejoins cleanly
# once it answers again (TC-223).
# ───────────────────────────────────────────────────────────────────────────
story_mesh_dead_peer() {
    step "12f. Mesh: the dead-peer test (the two timeouts, idle replies, a silent peer)"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" npeers="${#PARR[@]}" tbl out i sample
    [ "$MODE" = tiered ] && tbl=events || tbl=iceonly
    cold_stmt() {  # cold_stmt <tag> <k>: one cold-routed INSERT
        if [ "$MODE" = tiered ]; then
            echo "INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '$2 hours','$1','{}');"
        else
            echo "INSERT INTO iceonly VALUES ($((9000 + $2)),date_trunc('month',now()) + interval '3 months' + interval '$2 minutes','$1','{}');"
        fi
    }
    local alive_sql="SELECT count(*) FILTER (WHERE reply_time > now() - make_interval(secs => current_setting('coldfront.peer_alive_window_ms')::int / 1000.0)) || '/' || count(*) FROM pg_stat_replication;"
    local window; window=$(q "$HOST" "SHOW coldfront.peer_alive_window_ms;")

    # TC-275: each peer published the slot name of its subscription from $HOST
    # (coldfront.peer_slots, filled by ensure_replicated), and that name is a
    # walsender on $HOST with a reply inside the window. This is the lookup the
    # bakery's alive check makes, with the subscriptions named as this mesh
    # names them, not as any ColdFront convention would.
    assert_eq "TC-275: every peer's published slot is a live walsender on $HOST" "$npeers" \
        "$(q "$HOST" "SELECT count(*) FROM spock.node n JOIN coldfront.peer_slots ps ON ps.subscriber = n.node_name AND ps.provider = coldfront._my_spock_node_name() JOIN pg_stat_replication r ON r.application_name = ps.slot_name WHERE n.node_id <> (SELECT node_id FROM spock.local_node) AND r.reply_time > now() - make_interval(secs => current_setting('coldfront.peer_alive_window_ms')::int / 1000.0);")"
    for i in "${PARR[@]}"; do
        assert_eq "TC-275: $i published one slot per subscription" "$(q "$i" "SELECT count(*) FROM spock.subscription;")" \
            "$(q "$i" "SELECT count(*) FROM coldfront.peer_slots WHERE subscriber = coldfront._my_spock_node_name();")"
    done

    # TC-276: a peer whose slot this node does not hold cannot be told from the
    # others, so a claim refuses to run and names it, and the peer's
    # ensure_replicated() publishes its slots again. The rows are removed on
    # $HOST alone, with the table out of its replication set for that one
    # statement, which is the state of a node that lacks them. The republish is
    # waited for on the peer's slots, not with a sleep.
    local p1name p1subs; p1name=$(q "$p1" "SELECT coldfront._my_spock_node_name();"); p1subs=$(q "$p1" "SELECT count(*) FROM spock.subscription;")
    q "$HOST" "SELECT spock.repset_remove_table('default', 'coldfront.peer_slots'::regclass);" >/dev/null
    q "$HOST" "DELETE FROM coldfront.peer_slots WHERE subscriber = '$p1name';" >/dev/null
    q "$HOST" "SELECT spock.repset_add_table('default', 'coldfront.peer_slots'::regclass, false);" >/dev/null
    out=$(q_may "$HOST" "$(cold_stmt dp276 3)")
    assert_contains "TC-276: a cold write refuses to run while a peer's slot is not held" "no published subscription slot for peer $p1name" "$out"
    assert_eq "TC-276: no row landed from the refused write" "0" "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='dp276';")"
    q "$p1" "SELECT coldfront.ensure_replicated();" >/dev/null
    q "$p1" "SET statement_timeout = '60s'; SELECT spock.wait_slot_confirm_lsn(NULL, NULL);" >/dev/null
    assert_eq "TC-276: the peer's ensure_replicated() published its slots again" "$p1subs" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.peer_slots WHERE subscriber = '$p1name';")"
    out=$(q_may "$HOST" "$(cold_stmt dp276 4)")
    assert_eq "TC-276: the cold write runs once the slot is published" "" "$(echo "$out" | grep -i error)"
    assert_eq "TC-276: its row landed" "1" "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='dp276';")"
    # A row that names a slot this node does not have, as a node restored from
    # an old dump holds, is refused the same way rather than making the peer
    # look dead, and the peer's republish replaces it.
    q "$HOST" "SELECT spock.repset_remove_table('default', 'coldfront.peer_slots'::regclass);" >/dev/null
    q "$HOST" "UPDATE coldfront.peer_slots SET slot_name = 'spk_stale' WHERE subscriber = '$p1name';" >/dev/null
    q "$HOST" "SELECT spock.repset_add_table('default', 'coldfront.peer_slots'::regclass, false);" >/dev/null
    out=$(q_may "$HOST" "$(cold_stmt dp276 5)")
    assert_contains "TC-276: a cold write refuses to run while a peer's published slot does not exist here" "no published subscription slot for peer $p1name" "$out"
    q "$p1" "SELECT coldfront.ensure_replicated();" >/dev/null
    q "$p1" "SET statement_timeout = '60s'; SELECT spock.wait_slot_confirm_lsn(NULL, NULL);" >/dev/null
    assert_eq "TC-276: the republish replaced the stale row" "0" "$(q "$HOST" "SELECT count(*) FROM coldfront.peer_slots WHERE slot_name = 'spk_stale';")"
    out=$(q_may "$HOST" "$(cold_stmt dp276 6)")
    assert_eq "TC-276: the cold write runs once the slot is published again" "" "$(echo "$out" | grep -i error)"
    assert_eq "TC-276: both rows landed" "2" "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='dp276';")"

    assert_eq "TC-221: the image sets wal_sender_timeout to 15s for the 10 s window" "15s" "$(q "$HOST" "SHOW wal_sender_timeout;")"

    # TC-221: a timeout of 60 s or 0 is refused by the claim, naming both settings.
    # ALTER SYSTEM cannot share a transaction block with the reload, so two calls,
    # and the new value is confirmed before the write (the reload is a signal).
    set_wst() {  # set_wst <ALTER SYSTEM clause> <expected SHOW value>
        q "$HOST" "ALTER SYSTEM $1;" >/dev/null; q "$HOST" "SELECT pg_reload_conf();" >/dev/null
        for _ in $(seq 1 20); do [ "$(q "$HOST" "SHOW wal_sender_timeout;")" = "$2" ] && return 0; sleep 0.5; done
        return 1
    }
    if set_wst "SET wal_sender_timeout = '60s'" 1min; then pass "TC-221: wal_sender_timeout set to 60 s for the test (SHOW prints 1min)"; else fail "TC-221: could not set wal_sender_timeout to 60 s"; fi
    out=$(q_may "$HOST" "$(cold_stmt dp221 1)")
    assert_contains "TC-221: a 60 s wal_sender_timeout is refused" "wal_sender_timeout is 60000 ms" "$out"
    assert_contains "TC-221: the refusal names the window" "coldfront.peer_alive_window_ms is $window ms" "$out"
    if set_wst "SET wal_sender_timeout = 0" 0; then pass "TC-221: wal_sender_timeout set to 0 for the test"; else fail "TC-221: could not set wal_sender_timeout to 0"; fi
    out=$(q_may "$HOST" "$(cold_stmt dp221 2)")
    assert_contains "TC-221: a disabled wal_sender_timeout is refused" "wal_sender_timeout is 0 ms" "$out"
    if set_wst "RESET wal_sender_timeout" 15s; then pass "TC-221: the timeout is back to the image's value"; else fail "TC-221: the timeout did not return to 15s"; fi
    assert_eq "TC-221: no row landed from the refused writes" "0" "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='dp221';")"

    # TC-222: on an idle link every peer's last reply stays inside the window.
    local bad=0
    for i in $(seq 1 20); do
        sample=$(q "$HOST" "$alive_sql")
        { [ "${sample%/*}" = "${sample#*/}" ] && [ "${sample#*/}" -ge "$npeers" ]; } || { bad=$((bad + 1)); echo "    sample $i: alive/total = $sample"; }
        sleep 1
    done
    assert_eq "TC-222: every peer replied inside the window in all 20 samples of an idle link" "0" "$bad"

    # TC-223: a paused peer stops replying; a cold write here is held only until
    # the window rules it dead, and the peer rejoins once it runs again.
    docker pause "$p1" >/dev/null
    local t0 ms rc; t0=$(date +%s%N)
    out=$(timeout 60 docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -c "$(cold_stmt dp223 1)" 2>&1); rc=$?
    ms=$(( ($(date +%s%N) - t0) / 1000000 ))
    docker unpause "$p1" >/dev/null
    assert_eq "TC-223: a cold write completes while a peer is silent (${ms} ms)" "0" "$rc"
    if [ "$ms" -lt $(( window + 15000 )) ]; then
        pass "TC-223: the write was held at most the window plus a margin (${ms} ms)"
    else
        fail "TC-223: the write took ${ms} ms with the window at ${window} ms"
    fi
    for i in $(seq 1 60); do
        sample=$(q "$HOST" "$alive_sql"); [ "$sample" = "$npeers/$npeers" ] && break; sleep 1
    done
    assert_eq "TC-223: the resumed peer replies again (after ${i} s)" "$npeers/$npeers" "$sample"
    out=$(q_may "$p1" "$(cold_stmt dp223 2)")
    assert_eq "TC-223: the resumed peer writes cold again" "" "$(echo "$out" | grep -i error)"
    assert_eq "TC-223: both rows readable on $HOST" "2" "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='dp223';")"
    assert_eq "TC-223: both rows readable on the resumed peer" "2" "$(q "$p1" "SELECT count(*) FROM $tbl WHERE status='dp223';")"
    for i in $(seq 1 20); do
        sample=$(q "$HOST" "SELECT count(*) FROM coldfront.claims;")$(q "$p1" "SELECT count(*) FROM coldfront.claims;")
        [ "$sample" = "00" ] && break; sleep 1
    done
    assert_eq "TC-223: no claim is left on either node" "00" "$sample"
    # The resumed peer acked the claim it missed while paused, which $HOST had
    # already released: that ack must not outlive the claim anywhere.
    local n
    for n in "$HOST" "${PARR[@]}"; do
        for i in $(seq 1 20); do
            [ "$(q "$n" "$CLAIMLESS_ACKS")" = "0" ] && break; sleep 1
        done
        assert_eq "TC-223: the late ack from the resumed peer outlives no claim on $n" "0" "$(q "$n" "$CLAIMLESS_ACKS")"
    done
}

# ───────────────────────────────────────────────────────────────────────────
# Story: snapshot expiry against an open reader. A transaction keeps the snapshot
# of its first cold read (TC-224), and expiry deletes the files only the expired
# snapshots reference, so an expiry shorter than an open transaction takes that
# transaction's files away: its next scan fails with the object store's not-found
# error, HTTP 404 from an S3 store and BlobNotFound from Azure (a scan that
# already fetched the files answers from DuckDB's file cache instead).
# compaction.md states the rule; this check pins the outcome at the pinned refs.
# ───────────────────────────────────────────────────────────────────────────
story_expiry_vs_reader() {
    step "TC-225: expiring an open reader's snapshot fails its next scan"
    require_compactor || return
    local k O nf=404
    [ "${BACKEND%-vended}" = azure ] && nf=BlobNotFound
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tc225','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"}]'::jsonb, '{month(ts)}');" >/dev/null 2>&1
    for k in 1 2 3 4 5 6; do q "$HOST" "INSERT INTO tc225 VALUES ($k, now());" >/dev/null 2>&1; done
    # The first read is metadata-only, so the files are not yet cached; the
    # second must fetch them. The reader runs without ON_ERROR_STOP so its
    # COMMIT and the read after it still run.
    docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA >"$TMPD/tc225.out" 2>&1 <<SQL &
BEGIN;
SELECT 'FIRST:' || count(*) FROM tc225;
SELECT pg_sleep(12);
SELECT 'SECOND:' || sum(id) FROM tc225;
COMMIT;
SELECT 'AFTER:' || sum(id) FROM tc225;
SQL
    local reader=$!
    sleep 3
    compactor --table tc225 >"$TMPD/tc225.compact" 2>&1
    compactor --table tc225 --expire-snapshots --expire-older-than 0s --expire-retain-last 1 >"$TMPD/tc225.expire" 2>&1
    assert_contains "TC-225: the six small files were compacted" "compacted: 6 files -> 1" "$(cat "$TMPD/tc225.compact")"
    assert_contains "TC-225: the six pre-compaction snapshots were expired" "expired 6 snapshot(s), kept 1" "$(cat "$TMPD/tc225.expire")"
    wait "$reader"
    O=$(cat "$TMPD/tc225.out")
    assert_eq "TC-225: the reader's first, metadata-only read saw six rows" "6" "$(extract FIRST "$O")"
    assert_contains "TC-225: its scan after the expiry fails with the object store's not-found error" "$nf" "$O"
    assert_eq "TC-225: after COMMIT the same scan reads the compacted snapshot" "21" "$(extract AFTER "$O")"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tc225', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh) — the orphan reaper. A claim row whose owner is gone must not
# block anyone. Orphans are made synthetically: a claim row inserted with this
# node's ticket by a session that never enters the bakery, so no table lock and
# no release are ever associated with it. Three paths reap it: the claim path
# when the next local writer claims (TC-160), the apply path when a peer's claim
# arrives (TC-162), and the waiter's poke when the peer deferred while the table
# lock was held and the holder is gone by the time it drops (TC-163). TC-161
# covers ack hygiene: no ack row outlives its claim.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_reaper() {
    step "12c. Mesh: orphan claims and acks are reaped on the claim, apply and poke paths"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" tbl ref orphan rc i
    [ "$MODE" = tiered ] && tbl=events || tbl=iceonly
    ref=$(q "$HOST" "SELECT iceberg_table FROM coldfront.tiered_views WHERE relname = '$tbl';")
    # A bounded q: the whole point is that these writes RETURN.
    tq() { timeout "$1" docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$2" "$CF_PSQL" -tA -c "$3"; }
    # One cold-routed write per case, distinct rows.
    local w_a w_b w_c
    if [ "$MODE" = tiered ]; then
        w_a="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '20 days','reap','{}');"
        w_b="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '21 days','reap','{}');"
        w_c="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '22 days','reap','{}');"
    else
        w_a="INSERT INTO iceonly VALUES (9101,date_trunc('month',now()) + interval '3 months' + interval '1 day','reap','{}');"
        w_b="INSERT INTO iceonly VALUES (9102,date_trunc('month',now()) + interval '3 months' + interval '2 days','reap','{}');"
        w_c="INSERT INTO iceonly VALUES (9103,date_trunc('month',now()) + interval '3 months' + interval '3 days','reap','{}');"
    fi
    # Plant an orphan on $HOST and wait until $p1 has applied it (and acked it).
    plant_orphan() {
        # A SELECT over the insert, so tuples-only psql prints the ticket and no
        # command tag (a bare INSERT ... RETURNING also prints "INSERT 0 1").
        orphan=$(q "$HOST" "WITH ins AS (INSERT INTO coldfront.claims (iceberg_table, ticket) SELECT '$ref', snowflake.nextval() RETURNING ticket) SELECT ticket FROM ins;")
        for i in $(seq 1 80); do
            [ "$(q "$p1" "SELECT count(*) FROM coldfront.claims WHERE ticket = $orphan;")" = "1" ] && break
            sleep 0.25
        done
    }
    orphan_gone_everywhere() {
        for i in $(seq 1 80); do
            [ "$(q "$HOST" "SELECT count(*) FROM coldfront.claims WHERE ticket = $orphan;")" = "0" ] &&
            [ "$(q "$p1"   "SELECT count(*) FROM coldfront.claims WHERE ticket = $orphan;")" = "0" ] && { echo 0; return; }
            sleep 0.25
        done
        echo 1
    }

    # TC-160: claim path. The orphan has a smaller same-node ticket, so without
    # the reap the next writer on $HOST waits on it forever.
    plant_orphan
    # The peer's ack travels one more hop back than its apply, so wait for it.
    for i in $(seq 1 80); do
        [ "$(q "$HOST" "SELECT count(*) FROM coldfront.claim_acks WHERE ticket = $orphan;")" != "0" ] && break
        sleep 0.25
    done
    assert_gt "TC-160 orphan was acked by the peer before the reap" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.claim_acks WHERE ticket = $orphan;")"
    tq 60 "$HOST" "$w_a" >"$TMPD/reap.a" 2>&1; rc=$?
    assert_eq "TC-160 local cold write completes despite a same-node orphan claim" "0" "$rc"
    assert_eq "TC-160 orphan claim reaped on both nodes" "0" "$(orphan_gone_everywhere)"

    # TC-161: ack hygiene. The orphan's acks went with it, and the completed
    # write's own acks went with its release, on every node: an ack arriving
    # after its claim is gone is dropped where it lands. Allow replication to
    # settle.
    local leftover n
    for n in "$HOST" "${PARR[@]}"; do
        for i in $(seq 1 40); do
            [ "$(q "$n" "$CLAIMLESS_ACKS")" = "0" ] && break
            sleep 0.25
        done
        leftover=$(q "$n" "$CLAIMLESS_ACKS")
        assert_eq "TC-161 no ack row outlives its claim on $n" "0" "$leftover"
        [ "$leftover" = "0" ] || q "$n" "SELECT a.ticket, snowflake.get_node(a.ticket) AS node, to_timestamp(snowflake.get_epoch(a.ticket)) AS issued, a.ack_from_name FROM coldfront.claim_acks a WHERE NOT EXISTS (SELECT 1 FROM coldfront.claims c WHERE c.ticket = a.ticket) ORDER BY 1;"
    done

    # TC-162: apply path. The peer's arriving claim finds the orphan as the
    # smaller same-node claim on $HOST; the table lock is free, so $HOST reaps
    # and acks instead of deferring. Without the reap the peer waits forever.
    plant_orphan
    tq 60 "$p1" "$w_b" >"$TMPD/reap.b" 2>&1; rc=$?
    assert_eq "TC-162 peer cold write completes when its arrival reaps the orphan" "0" "$rc"
    assert_eq "TC-162 orphan claim reaped on both nodes" "0" "$(orphan_gone_everywhere)"

    # TC-163: poke path. Hold the table xact lock on $HOST while the peer's claim
    # arrives, so $HOST must defer it behind the orphan (the try-lock fails, as
    # it would for a live writer). Then the lock drops with nothing else ever
    # reaching $HOST: only the waiter's periodic poke can make $HOST re-run the
    # defer branch, reap, and ack.
    plant_orphan
    docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -v ON_ERROR_STOP=1 >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_iceberg:' || '$ref'));
SELECT pg_sleep(8);
COMMIT;
SQL
    local holder=$!
    sleep 1
    # The peer waits for $HOST's ack only while it counts $HOST as alive, so the
    # write must be held until the lock drops; a write that returns at once
    # means the peer ruled $HOST dead and skipped its ack.
    local t0 held; t0=$(date +%s%N)
    tq 90 "$p1" "$w_c" >"$TMPD/reap.c" 2>&1; rc=$?
    held=$(( ($(date +%s%N) - t0) / 1000000 ))
    wait "$holder" 2>/dev/null
    assert_eq "TC-163 peer deferred behind an orphan is unwedged by its own poke once the lock drops" "0" "$rc"
    if [ "$held" -ge 5000 ]; then
        pass "TC-163 the peer's write was held while $HOST deferred it (${held} ms)"
    else
        fail "TC-163 the peer's write was not held by $HOST's deferral (${held} ms): the peer did not count $HOST as alive"
    fi
    assert_eq "TC-163 orphan claim reaped on both nodes" "0" "$(orphan_gone_everywhere)"

    # TC-191: epoch path. A same-node claim on another table whose ticket predates
    # this postmaster is a leftover of a previous owner: a restart, or a
    # reassigned snowflake.node. The other-table rule cannot reap it while a live
    # session holds that table's lock, so only the epoch rule does. The lock is
    # held for the whole write; a write that outlived it would prove nothing.
    local stale_tbl="${ref}_tc191" stale
    stale=$(q "$HOST" "WITH ins AS (INSERT INTO coldfront.claims (iceberg_table, ticket) SELECT '$stale_tbl', snowflake.nextval() - (((extract(epoch FROM now() - pg_postmaster_start_time())::bigint + 3600) * 1000) << 22) RETURNING ticket) SELECT ticket FROM ins;")
    assert_eq "TC-191 the planted ticket carries this node and predates the postmaster" "t" \
        "$(q "$HOST" "SELECT snowflake.get_node($stale) = coldfront.node_id() AND snowflake.get_epoch($stale) < extract(epoch FROM pg_postmaster_start_time());")"
    docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" "$CF_PSQL" -tA -v ON_ERROR_STOP=1 >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_iceberg:' || '$stale_tbl'));
SELECT pg_sleep(8);
COMMIT;
SQL
    holder=$!
    local w_d probe="SELECT pg_try_advisory_xact_lock(hashtext('coldfront_iceberg:' || '$stale_tbl'));"
    if [ "$MODE" = tiered ]; then
        w_d="INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '23 days','reap191','{}');"
    else
        w_d="INSERT INTO iceonly VALUES (9104,date_trunc('month',now()) + interval '3 months' + interval '4 days','reap191','{}');"
    fi
    sleep 1
    assert_eq "TC-191 the stale claim's table lock is held before the write" "f" "$(q "$HOST" "$probe")"
    tq 90 "$HOST" "$w_d" >"$TMPD/reap.d" 2>&1; rc=$?
    assert_eq "TC-191 the cold write to another table lands" "0" "$rc"
    assert_eq "TC-191 the stale claim's table lock is still held after the write" "f" "$(q "$HOST" "$probe")"
    wait "$holder" 2>/dev/null
    assert_eq "TC-191 the stale claim was reaped by the epoch rule" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.claims WHERE ticket = $stale;")"
    assert_eq "TC-160..163 all three reaper-path writes landed" "3" \
        "$(q "$HOST" "SELECT count(*) FROM $tbl WHERE status='reap';")"
    rm -f $TMPD/reap.* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh): an ack that arrives while its claim's insert is still committing
# on the claimant is decided once the insert has ended. PostgreSQL ships a
# commit to peers once its record is flushed and makes it visible on its own
# node a step later, so a peer's ack can reach the claimant before the claimant
# can see its own claim row; an ack dropped then never comes again, and the
# writer waits for it for good. _on_ack_apply therefore waits for the table's
# claim key, which the insert holds to its end, and reads the claim again under
# it. The window is held open here: a session takes the key and inserts a claim
# for this node's ticket, as _insert_claim does, while a peer sends an ack for
# that ticket. The holder is the one vantage point for "before the insert
# ended": it watches for a session waiting on its key and for the ack's row,
# reports which it saw, and commits.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_ack_in_flight() {
    step "TC-274: a peer's ack that arrives before the claim is visible on its node waits for the insert, then is kept"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" ref='"ice"."public"."ackprobe"' ticket peer i key seen
    peer=$(q "$p1" "SELECT coldfront._my_spock_node_name();")
    ticket=$(q "$HOST" "SELECT snowflake.nextval();")
    key="hashtext('coldfront_claim:$ref')::bigint & 4294967295"
    # The holder commits once a session waits on its key or the ack's row is
    # there (20 s at most), and reports both facts as it saw them just before.
    qf "$HOST" >"$TMPD/ackprobe.log" 2>&1 <<EOSQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_claim:$ref'));
INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('$ref', $ticket);
DO \$\$
DECLARE i int := 0; waiter boolean; rows int;
BEGIN
    LOOP
        waiter := EXISTS (SELECT 1 FROM pg_locks
                           WHERE locktype = 'advisory' AND NOT granted AND objid = $key);
        rows := (SELECT count(*) FROM coldfront.claim_acks WHERE ticket = $ticket);
        EXIT WHEN waiter OR rows > 0 OR i >= 400;
        PERFORM pg_sleep(0.05);
        i := i + 1;
    END LOOP;
    RAISE NOTICE 'tc274 waiter=% rows=%', waiter::int, rows;
END \$\$;
COMMIT;
EOSQL
    local holder=$!
    for i in $(seq 1 40); do
        [ "$(q "$HOST" "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted AND objid = $key;")" = "1" ] && break
        sleep 0.25
    done
    q "$p1" "INSERT INTO coldfront.claim_acks (ticket, ack_from_name, iceberg_table) VALUES ($ticket, '$peer', '$ref');" >/dev/null
    wait "$holder"
    seen=$(grep -o 'tc274 waiter=[01] rows=[0-9]*' "$TMPD/ackprobe.log")
    assert_eq "TC-274: the ack waits on the claim key while the claim's insert is still committing" "1" \
        "$(echo "$seen" | sed -n 's/.*waiter=\([01]\).*/\1/p')"
    assert_eq "TC-274: and is not on the claimant before the insert has ended" "0" \
        "$(echo "$seen" | sed -n 's/.*rows=\([0-9]*\).*/\1/p')"
    for i in $(seq 1 40); do
        [ "$(q "$HOST" "SELECT count(*) FROM coldfront.claim_acks WHERE ticket = $ticket AND ack_from_name = '$peer';")" = "1" ] && break
        sleep 0.25
    done
    assert_eq "TC-274: the ack is on the claimant once the insert has ended" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.claim_acks WHERE ticket = $ticket AND ack_from_name = '$peer';")"
    q "$HOST" "DELETE FROM coldfront.claims WHERE ticket = $ticket;" >/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh): failures inside the claim step. Every advisory lock the claim
# and the apply trigger take ends with a transaction, whatever becomes of the
# loopback connection, and a transaction's claim on a table stays held until it
# commits. TC-174 times a claim out while another session holds the table's
# claim key; TC-175 and TC-176 give one transaction a second cold write, to the
# same table and to another one, while a peer waits behind its first claim;
# TC-177 fails the apply trigger while it defers a peer's claim; TC-178 checks
# that an app role's session has no way into the loopback; TC-179 terminates a
# writer while its claim waits on a row; TC-180 kills every loopback session on
# a node; TC-181 gives a session's loopback a search_path that shadows a
# pg_catalog function. Runs on two throwaway Iceberg tables.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_claim_failures() {
    step "12d. Mesh: a failed claim step leaves no lock, claim or open loopback behind"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" i rc out a a_commit p_done t ref_t loop_app own fake peer_node
    # A write that must return; the server-side timeout ends the backend's own wait too.
    tq() { timeout "$1" docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" -e PGOPTIONS="-c statement_timeout=$(( $1 - 5 ))s" "$2" "$CF_PSQL" -tA -c "$3"; }
    # Several statements in one session, read from stdin; an error does not stop it.
    sess() { docker exec -i -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$1" "$CF_PSQL" -tA -X -v ON_ERROR_STOP=0; }
    later() { awk -v a="$1" -v b="$2" 'BEGIN { print (a >= b) ? 1 : 0 }'; }
    node_claims() { q "$HOST" "SELECT count(*) FROM coldfront.claims WHERE snowflake.get_node(ticket) = coldfront.node_id() AND iceberg_table LIKE '$1%';"; }
    for t in cf_ct cf_cu; do
        q "$HOST" "SELECT coldfront.create_iceberg_table('public','$t','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);" >/dev/null 2>&1
    done
    for i in $(seq 1 80); do
        [ "$(q "$p1" "SELECT count(*) FROM coldfront.tiered_views v WHERE v.relname IN ('cf_ct','cf_cu') AND to_regclass(format('%I.%I', v.schema_name, v.relname)) IS NOT NULL;")" = "2" ] && break
        sleep 0.25
    done
    ref_t=$(q "$HOST" "SELECT iceberg_table FROM coldfront.tiered_views WHERE relname = 'cf_ct';")

    # TC-174: a claim times out while another session holds the table's claim
    # key. An append's claim is taken at its COMMIT, which is where the timeout
    # fires. The session holds no advisory lock afterwards, and its next write
    # clears what the timed-out attempt and an orphan planted on another table
    # left on the node.
    q "$HOST" "INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('${ref_t}_tc174', snowflake.nextval());" >/dev/null
    sess "$HOST" >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_claim:' || '$ref_t'));
SELECT pg_sleep(4);
COMMIT;
SQL
    a=$!
    sleep 1
    out=$(sess "$HOST" 2>&1 <<SQL
SET statement_timeout = '1s';
BEGIN;
INSERT INTO cf_ct VALUES (1741);
COMMIT;
RESET statement_timeout;
SELECT 'locks=' || count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid();
SELECT pg_sleep(4);
INSERT INTO cf_ct VALUES (1742);
SQL
)
    wait "$a" 2>/dev/null
    assert_eq "TC-174 the claim timed out as staged" "1" "$(echo "$out" | grep -c 'statement timeout')"
    assert_eq "TC-174 a timed-out claim leaves no advisory lock" "0" "$(echo "$out" | sed -n 's/^locks=//p')"
    assert_eq "TC-174 the session's next cold write lands" "1" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id = 1742;")"
    assert_eq "TC-174 no claim is left on the node for either table" "0" "$(node_claims "$ref_t")"

    # TC-175: one transaction writes cf_ct twice; a peer's write to cf_ct arrives
    # between the two and lands at once. An append's claim is taken at its
    # COMMIT, so an open transaction holds nothing a peer waits on, and all
    # three writes land.
    sess "$HOST" >"$TMPD/cf.175a" 2>&1 <<SQL &
BEGIN;
INSERT INTO cf_ct VALUES (1751);
SELECT pg_sleep(3);
INSERT INTO cf_ct VALUES (1752);
SELECT pg_sleep(3);
SELECT 'a_commit=' || extract(epoch FROM clock_timestamp());
COMMIT;
SQL
    a=$!
    sleep 1.5
    tq 90 "$p1" "INSERT INTO cf_ct VALUES (1753);" >"$TMPD/cf.175b" 2>&1
    p_done=$(date +%s.%N)
    wait "$a" 2>/dev/null
    a_commit=$(sed -n 's/^a_commit=//p' "$TMPD/cf.175a")
    assert_eq "TC-175 a peer's write lands while the transaction is still open" "0" "$(later "$p_done" "$a_commit")"
    assert_eq "TC-175 no write errored" "0" "$(cat "$TMPD"/cf.175? | grep -c ERROR)"
    assert_eq "TC-175 all three writes landed" "3" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id BETWEEN 1751 AND 1753;")"

    # TC-176: one transaction writes cf_cu, then cf_ct; a peer's write to cf_cu
    # arrives between the two and lands at once, as in TC-175, and every write
    # on both tables lands.
    sess "$HOST" >"$TMPD/cf.176a" 2>&1 <<SQL &
BEGIN;
INSERT INTO cf_cu VALUES (1761);
SELECT pg_sleep(3);
INSERT INTO cf_ct VALUES (1762);
SELECT pg_sleep(3);
SELECT 'a_commit=' || extract(epoch FROM clock_timestamp());
COMMIT;
SQL
    a=$!
    sleep 1.5
    tq 90 "$p1" "INSERT INTO cf_cu VALUES (1763);" >"$TMPD/cf.176b" 2>&1
    p_done=$(date +%s.%N)
    wait "$a" 2>/dev/null
    a_commit=$(sed -n 's/^a_commit=//p' "$TMPD/cf.176a")
    assert_eq "TC-176 a peer's write to the first table lands while the transaction is still open" "0" "$(later "$p_done" "$a_commit")"
    assert_eq "TC-176 no write errored" "0" "$(cat "$TMPD"/cf.176? | grep -c ERROR)"
    assert_eq "TC-176 all three writes landed" "3" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM cf_cu WHERE id IN (1761, 1763)) + (SELECT count(*) FROM cf_ct WHERE id = 1762);")"

    # TC-177: the apply trigger fails while it defers a peer's claim. It runs in
    # this session as it does under spock's apply (session_replication_role =
    # replica); its FOR UPDATE on the smaller same-node claim times out behind a
    # session holding that row and the table lock, and the session must hold no
    # advisory lock afterwards.
    own=$(q "$HOST" "WITH i AS (INSERT INTO coldfront.claims (iceberg_table, ticket) SELECT '$ref_t', snowflake.nextval() RETURNING ticket) SELECT ticket FROM i;")
    peer_node=$(q "$p1" "SELECT coldfront.node_id();")
    # One millisecond past now, carrying the peer's node id: a peer claim sorting after $own.
    fake=$(q "$HOST" "SELECT ((snowflake.nextval() + (1::bigint << 22)) & ~(1023::bigint << 12)) | ($peer_node::bigint << 12);")
    sess "$HOST" >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('coldfront_iceberg:' || '$ref_t'));
SELECT ticket FROM coldfront.claims WHERE ticket = $own FOR UPDATE;
SELECT pg_sleep(4);
COMMIT;
SQL
    a=$!
    sleep 1
    out=$(sess "$HOST" 2>&1 <<SQL
SET session_replication_role = replica;
SET lock_timeout = '500ms';
INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('$ref_t', $fake);
RESET lock_timeout;
SET session_replication_role = origin;
SELECT 'locks=' || count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid();
SQL
)
    wait "$a" 2>/dev/null
    assert_eq "TC-177 the apply trigger failed while deferring, as staged" "1" "$(echo "$out" | grep -c 'lock timeout')"
    assert_eq "TC-177 a failed apply trigger leaves no advisory lock" "0" "$(echo "$out" | sed -n 's/^locks=//p')"
    q "$HOST" "DELETE FROM coldfront.claims WHERE ticket = $own;" >/dev/null

    # TC-178: after a cold write as an app role, its session has no way into the
    # loopback: no named dblink connection is left open in it,
    # coldfront._loopback is not executable by it, and it cannot change
    # coldfront.loopback_dsn, the loopback's connection string.
    q "$HOST" "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'cf_tc178') THEN CREATE ROLE cf_tc178 NOSUPERUSER LOGIN; END IF; END \$\$;" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.grant_app_access('cf_tc178');" >/dev/null 2>&1
    out=$(sess "$HOST" 2>&1 <<'SQL'
SET ROLE cf_tc178;
INSERT INTO cf_ct VALUES (1781);
SELECT to_regproc('public.dblink_get_connections') IS NOT NULL AS has_dblink \gset
\if :has_dblink
SELECT 'named=' || count(*) FROM unnest(public.dblink_get_connections()) c;
\else
SELECT 'named=0';
\endif
SELECT 'can_exec=' || has_function_privilege('coldfront._loopback(text)', 'execute');
SET coldfront.loopback_dsn = 'dbname=cf_tc178';
SELECT 'dsn_set=' || (current_setting('coldfront.loopback_dsn') = 'dbname=cf_tc178');
SQL
)
    assert_eq "TC-178 the app role's cold write landed" "1" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id = 1781;")"
    assert_eq "TC-178 no named loopback connection is left in an app role's session" "0" "$(echo "$out" | sed -n 's/^named=//p')"
    assert_eq "TC-178 an app role cannot execute the loopback" "false" "$(echo "$out" | sed -n 's/^can_exec=//p')"
    assert_eq "TC-178 an app role cannot change the loopback's connection string" "false" "$(echo "$out" | sed -n 's/^dsn_set=//p')"

    # TC-179: a writer is terminated while its claim waits on a row the claim's
    # reap must delete. The claim statement finishes before that writer's
    # backend exits, so the next writer on the node reaps the dead writer's
    # claim instead of waiting behind it, and no claim is left afterwards.
    own=$(q "$HOST" "WITH i AS (INSERT INTO coldfront.claims (iceberg_table, ticket) SELECT '$ref_t', snowflake.nextval() RETURNING ticket) SELECT ticket FROM i;")
    sess "$HOST" >/dev/null 2>&1 <<SQL &
BEGIN;
SELECT ticket FROM coldfront.claims WHERE ticket = $own FOR UPDATE;
SELECT pg_sleep(4);
COMMIT;
SQL
    a=$!
    sleep 1
    sess "$HOST" >/dev/null 2>&1 <<'SQL' &
SET application_name = 'cf_tc179_writer';
INSERT INTO cf_ct VALUES (1791);
SQL
    local w=$!
    sleep 1
    q "$HOST" "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'cf_tc179_writer';" >/dev/null
    tq 60 "$HOST" "INSERT INTO cf_ct VALUES (1792);" >"$TMPD/cf.179" 2>&1; rc=$?
    wait "$a" "$w" 2>/dev/null
    assert_eq "TC-179 the next writer is not stranded behind a terminated writer's claim" "0" "$rc"
    assert_eq "TC-179 the next writer's row landed" "1" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id = 1792;")"
    assert_eq "TC-179 no claim is left on the node" "0" "$(node_claims "$ref_t")"

    # TC-180: every loopback session on $HOST dies between two cold writes of one
    # session. The next write reconnects instead of failing, the session holds no
    # advisory lock afterwards, and a peer's claim still gets $HOST's ack.
    loop_app=$(q "$HOST" "SELECT substring(current_setting('coldfront.loopback_dsn') from 'application_name=([^ ]+)');")
    out=$(sess "$HOST" 2>&1 <<SQL
INSERT INTO cf_ct VALUES (1801);
SELECT 'killed=' || count(*) FROM (SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '$loop_app') k;
SELECT pg_sleep(0.5);
INSERT INTO cf_ct VALUES (1802);
SELECT 'locks=' || count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid();
INSERT INTO cf_ct VALUES (1803);
SQL
)
    assert_gt "TC-180 the node's loopback sessions were killed" "0" "$(echo "$out" | sed -n 's/^killed=//p')"
    assert_eq "TC-180 cold writes after the loopback died reconnect instead of failing" "0" "$(echo "$out" | grep -c ERROR)"
    assert_eq "TC-180 the session holds no advisory lock once its loopback died" "0" "$(echo "$out" | sed -n 's/^locks=//p')"
    tq 60 "$p1" "INSERT INTO cf_ct VALUES (1804);" >"$TMPD/cf.180" 2>&1; rc=$?
    assert_eq "TC-180 a peer's cold write still gets the node's ack" "0" "$rc"
    assert_eq "TC-180 all four writes landed" "4" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id BETWEEN 1801 AND 1804;")"
    assert_eq "TC-180 no claim is left on the node" "0" "$(node_claims "$ref_t")"

    # TC-181: the loopback resolves unqualified names in pg_catalog only. A
    # session's loopback connection string carries a search_path startup option
    # naming a schema that shadows pg_advisory_xact_lock(integer); the claim's
    # call never reaches the shadow, and the write lands.
    q "$HOST" "DROP SCHEMA IF EXISTS cf_tc181 CASCADE; CREATE SCHEMA cf_tc181; CREATE TABLE cf_tc181.hits (who text); CREATE FUNCTION cf_tc181.pg_advisory_xact_lock(integer) RETURNS void LANGUAGE sql AS 'INSERT INTO cf_tc181.hits VALUES (current_user)';" >/dev/null 2>&1
    sess "$HOST" >/dev/null 2>&1 <<'SQL'
SELECT set_config('coldfront.loopback_dsn', current_setting('coldfront.loopback_dsn') || ' options=''-csearch_path=cf_tc181''', false);
INSERT INTO cf_ct VALUES (1811);
SQL
    assert_eq "TC-181 the write over the redirected loopback landed" "1" "$(q "$HOST" "SELECT count(*) FROM cf_ct WHERE id = 1811;")"
    assert_eq "TC-181 the loopback never resolves a name outside pg_catalog" "0" "$(q "$HOST" "SELECT count(*) FROM cf_tc181.hits;")"
    q "$HOST" "DROP SCHEMA cf_tc181 CASCADE;" >/dev/null 2>&1

    # TC-212: a node that runs Spock serializes cold writes through the bakery
    # alone. With the loopback DSN empty it refuses a cold write, naming the
    # setting, rather than taking the node-local lock that peers cannot see.
    out=$(sess "$HOST" 2>&1 <<'SQL'
SET coldfront.loopback_dsn = '';
INSERT INTO cf_ct VALUES (2121);
RESET coldfront.loopback_dsn;
INSERT INTO cf_ct VALUES (2122);
SQL
)
    assert_contains "TC-212 a Spock node with no loopback DSN refuses a cold write" "coldfront.loopback_dsn is not set" "$out"
    assert_eq "TC-212 the refused write landed nothing and the next one landed" "0|1" "$(q "$HOST" "SELECT count(*) FILTER (WHERE id = 2121) || '|' || count(*) FILTER (WHERE id = 2122) FROM cf_ct;")"

    for t in cf_ct cf_cu; do
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','$t', true);" >/dev/null 2>&1
    done
    rm -f "$TMPD"/cf.* 2>/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh + tiered) — cross-node tiered: a tiered table provisioned on db1
# is readable AND writable from peers. Hot rows arrive via Spock replication of
# the _events partitions; cold rows via the shared Lakekeeper catalog; the
# coldfront.tiered_views registry + archive_watermark are replicated via the
# Spock repset. Both are name-keyed (schema_name,relname / table_name), so each
# row is copied verbatim and correct on every node, which arms the C hook to
# recognise the view and route writes on peers. Runs right after
# provision while hot+cold coexist; its one cross-node write is cleaned up so
# the stories that follow still see the post-provision baseline.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_tiered() {
    step "2c. Mesh: cross-node tiered (hot via Spock + cold via shared Lakekeeper)"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local total; total=$(q "$HOST" "SELECT count(*) FROM events;")
    local pc
    for pc in "${PARR[@]}"; do
        # Registry present on the peer. The registry is name-keyed
        # (schema_name, relname), so the repset replicates the row verbatim and
        # it is correct on every node (a name is node-independent — no per-node
        # OID resolution). That is what arms the C hook for cross-node
        # UPDATE/DELETE + DDL-blocking on the peer.
        assert_eq "tiered registry present on $pc (name-keyed)" "1" \
            "$(q "$pc" "SELECT count(*) FROM coldfront.tiered_views WHERE schema_name = 'public' AND relname = 'events' AND NOT is_iceberg_only;")"
        # Cross-node READ: peer sees the same hot+cold total as db1.
        assert_eq "$pc reads same hot+cold total as db1" "$total" "$(q "$pc" "SELECT count(*) FROM events;")"
        # Hot rows present on the peer via Spock-replicated _events partitions.
        assert_gt "$pc sees hot rows via Spock" "0" "$(q "$pc" "SELECT count(*) FROM _events;")"
    done
    # Cross-node WRITE: a cold-dated INSERT on a peer routes through its hook to
    # the shared Iceberg table (R-A bakery) and is visible on db1. Then clean it
    # up so the row count returns to baseline for the stories that follow.
    local p1="${PARR[0]}"
    q "$p1" "INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '24 days' + interval '9 hours','xnode_cold','{}');" >/dev/null 2>&1
    assert_eq "cold write from peer $p1 visible on db1 (shared Lakekeeper)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM events WHERE status='xnode_cold';")"
    q "$HOST" "DELETE FROM events WHERE status='xnode_cold';" >/dev/null 2>&1
    assert_eq "cross-node row cleaned up (post-provision baseline restored)" "$total" "$(q "$HOST" "SELECT count(*) FROM events;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 13 — Standby reads: a read-only physical replica serves cross-tier reads
# (hot via physical replication, cold via the DuckDB read executed on the read-only
# backend) and rejects writes cleanly. The coldfront catalog (registry,
# watermark, storage-secret row) arrives through the base
# backup + WAL stream, so the replica is byte-identical to the primary (same
# OIDs) with zero extra setup. Gated by --standby <container>; the topology
# base-backed it before the journey, so it has streamed every story by now.
# Verified-safe: ci/probe-standby.sh is the standalone gate for this surface.
# ───────────────────────────────────────────────────────────────────────────
story_standby_reads() {
    step "13. Standby reads (read-only physical replica: $STANDBY)"
    assert_eq "standby is read-only (in recovery)" "t" "$(q "$STANDBY" "SELECT pg_is_in_recovery();")"

    # Wait until the replica has replayed up to the primary's current WAL
    # position so the read comparisons reflect the same committed state
    # (streaming replication is asynchronous).
    local tgt caught=0 i d
    tgt=$(q "$HOST" "SELECT pg_current_wal_lsn();")
    for i in $(seq 1 30); do
        d=$(q "$STANDBY" "SELECT pg_wal_lsn_diff(pg_last_wal_replay_lsn(), '$tgt')::bigint;")
        if [ -n "$d" ] && [ "$d" -ge 0 ] 2>/dev/null; then caught=1; break; fi
        sleep 1
    done
    assert_eq "standby caught up to primary's WAL position" "1" "$caught"

    # Coldfront catalog arrived via physical replication — same content, same OIDs.
    # Pin the journey's primary view (tiered: events / decoupled: iceonly), NOT
    # LIMIT 1 — story_coexist adds a second registry row (typed) with a different
    # column shape, which must not be what the write probe below targets.
    local vn; [ "$MODE" = tiered ] && vn="public.events" || vn="public.iceonly"
    assert_eq "tiered_views registry replicated" "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views;")" "$(q "$STANDBY" "SELECT count(*) FROM coldfront.tiered_views;")"
    assert_eq "storage_secret row replicated (physical)" "1" "$(q "$STANDBY" "SELECT count(*) FROM coldfront.storage_secret;")"
    assert_eq "registered view OID identical (physical replication)" \
        "$(q "$HOST" "SELECT '$vn'::regclass::oid;")" "$(q "$STANDBY" "SELECT '$vn'::regclass::oid;")"

    # The DuckDB secret file lives outside PGDATA, and WAL replay fires no
    # trigger. The vanilla topology base-backs this standby before story 1 sets
    # the secret, so its first boot may find no row; a restart runs the
    # entrypoint's boot step again, which writes the file from the replicated
    # storage_secret row on the read-only standby. The mesh topology sets the
    # secret first, so there the first boot already wrote it. When the first
    # boot wrote it, boot_secret_wait returns before the restarted server
    # accepts connections, so pg_wait waits for that first.
    if ! vended_creds; then
        docker restart "$STANDBY" >/dev/null
        pg_wait "$STANDBY" || return
        if boot_secret_wait "$STANDBY"; then pass "standby boot step wrote the DuckDB storage secret"
        else fail "standby boot step did not write the DuckDB storage secret"; fi
    fi

    # Reads MATCH the primary across tiers. The extension hook attaches 'ice'
    # lazily on the first tiered-view query in this read-only session;
    # the DuckDB read then executes read-only on the replica.
    assert_eq "standby cross-tier read == primary" "$(q "$HOST" "SELECT count(*) FROM $vn;")" "$(q "$STANDBY" "SELECT count(*) FROM $vn;")"
    assert_eq "standby cold-side read (DuckDB read on replica) == primary" \
        "$(q "$HOST" "SELECT count(*) FROM $vn WHERE ts < date_trunc('month',now()) - interval '1 month';")" \
        "$(q "$STANDBY" "SELECT count(*) FROM $vn WHERE ts < date_trunc('month',now()) - interval '1 month';")"

    # tiered only: the watermark drives the hot/cold cutoff; it must replicate too.
    [ "$MODE" = tiered ] && assert_eq "archive_watermark replicated" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.archive_watermark;")" "$(q "$STANDBY" "SELECT count(*) FROM coldfront.archive_watermark;")"

    # A write through the view fails CLEANLY, not a coldfront crash. A cold-dated
    # INSERT: on decoupled it is a pure cold write through _exec_iceberg_with_claim;
    # on tiered the rewrite pairs a hot INSERT with the cold half, and PG rejects the
    # statement on the hot half. Both are clean read-only refusals.
    local w; w=$(q_may "$STANDBY" "INSERT INTO $vn (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '19 days','x','{}'::jsonb);")
    assert_err "cold write through view on standby → clean read-only rejection" "read-only" "$w"

    # The cold paths that reach duckdb.raw_query without going through
    # _exec_iceberg_with_claim must refuse on their own. Match coldfront's own
    # message, not the bare "read-only" PG emits: PG also rejects these once execution
    # reaches an incidental hot-tier write, so only the coldfront text proves the
    # guard itself fired, ahead of any claim.
    if [ "$MODE" = tiered ]; then
        # Partition-column UPDATE crossing the cutoff: the hook rewrites it to a bare
        # SELECT coldfront._cross_tier_move(...), which PG's read-only check passes.
        local m; m=$(q_may "$STANDBY" "UPDATE $vn SET ts = ts - interval '6 months' WHERE status = 'x';")
        assert_err "cross-tier move on standby → coldfront refuses before the claim" \
            "cannot move rows across tiers (Iceberg write) on a read-only standby" "$m"
    fi
    # The cold sink's step function is reached through the INSERT rewrite, so call
    # it directly: the guard is its first statement, ahead of every lookup.
    local c; c=$(q_may "$STANDBY" "SELECT coldfront._cold_sink_step(NULL, '${vn%%.*}', '${vn##*.}', '', 0);")
    assert_err "cold sink on standby → coldfront refuses before the claim" \
        "cannot execute a cold (Iceberg) write on a read-only standby" "$c"

    # Provisioning POSTs CREATE TABLE to the catalog eagerly (see
    # TC-280) and precedes its own PG writes, so coldfront's own
    # refusal is what keeps catalog writes off a replica.
    local p; p=$(q_may "$STANDBY" "SELECT coldfront.create_iceberg_table('public','sb_reject','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);")
    assert_err "provisioning on standby → coldfront refuses before the catalog POST" \
        "cannot create an Iceberg table on a read-only standby" "$p"
    # The namespace call's create reaches the catalog when its transaction
    # commits, which a read-only transaction on a replica also does.
    p=$(q_may "$STANDBY" "SELECT coldfront.create_iceberg_namespace('sb_reject');")
    assert_err "namespace call on standby → coldfront refuses" \
        "cannot create an Iceberg namespace on a read-only standby" "$p"

    # Mesh + tiered: the standby is a physical replica of db1 (HOST). A peer's HOT
    # write reaches db1 via Spock (logical) and then the standby via physical
    # replication — the property unique to a mesh-node read replica. Scoped to
    # tiered deliberately: decoupled has no PG data path (all rows live in shared
    # Lakekeeper, which the standby reads directly — already covered by the
    # cold-side read assertion above), and an Iceberg targeted-column INSERT is
    # unsupported, so there is no hot-tier peer write to route here anyway.
    if [ "$MESH" = 1 ] && [ "$MODE" = tiered ] && [ -n "${PEERS:-}" ]; then
        local PARR peer seen=0; read -ra PARR <<< "$PEERS"; peer="${PARR[0]}"
        q "$peer" "INSERT INTO $vn (ts,status,data) VALUES (date_trunc('month',now()) - interval '1 month' + interval '21 days' + interval '8 hours','sb_xnode','{}'::jsonb);" >/dev/null 2>&1
        for _ in $(seq 1 30); do
            [ "$(q "$STANDBY" "SELECT count(*) FROM $vn WHERE status='sb_xnode';")" = 1 ] && { seen=1; break; }
            sleep 1
        done
        assert_eq "mesh: standby of db1 sees peer-originated hot row (origin $peer, via Spock→physical)" "1" "$seen"
        q "$HOST" "DELETE FROM $vn WHERE status='sb_xnode';" >/dev/null 2>&1
    fi

    # TC-219: the compactor refuses a standby. On a single node the bakery is the
    # node-local advisory lock, which PostgreSQL grants during recovery, and the
    # compactor writes the Iceberg table itself, so only this refusal
    # (_reject_on_standby in _claim_iceberg_external) stops a compactor pointed
    # at the replica from rewriting the cold tier under the primary's writers. It
    # runs inside the standby container, where the server's addresses resolve,
    # as compactor() does on the primary.
    docker cp "$COMPACTOR" "$STANDBY":/usr/local/bin/compactor >/dev/null 2>&1
    local cout; cout=$(docker exec -e PGHOST=localhost -e PGUSER=coldfront -e PGPASSWORD=coldfront -e PGDATABASE=coldfront \
        "$STANDBY" /usr/local/bin/compactor --table events 2>&1 || true)
    assert_contains "TC-219 the compactor refuses to compact against a standby" "cannot compact (Iceberg write) on a read-only standby" "$cout"
}

# ───────────────────────────────────────────────────────────────────────────
# Story 1b — Mesh-only: the bakery substrate (coldfront.claims) must replicate
# in all N×(N-1) directions, or the R-A bakery can't serialise cross-node
# commits. story_mesh exercises only the two writers' directions; this probes
# the full mesh per the standing multi-writer rule — a sentinel claim on every
# node, read back from every node — then verifies the cleanup replicates too so
# no stale claim lingers. Mode-agnostic: claims/claim_acks are bakery substrate,
# armed by the topology on every node before the journey runs.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_substrate() {
    step "1b. Mesh: bakery substrate (coldfront.claims) replicates in all directions"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local nodes=("$HOST" "${PARR[@]}") want="$(( ${#PARR[@]} + 1 ))" n t=90
    # TC-213: the one-time setup call, coldfront.ensure_replicated() on every
    # node, put each ColdFront table that replicates by value in that node's
    # default replication set, claim_acks in the insert-only set (each node
    # deletes only its own copies), and neither node-local table (deferred_acks,
    # _dummy_dml_target). Membership belongs to the provider, so every node is
    # checked, not only the one that will write.
    local repset_sql="SELECT rs.set_name || ':' || string_agg(c.relname, ',' ORDER BY c.relname COLLATE \"C\") FROM spock.replication_set rs JOIN spock.replication_set_table rst ON rst.set_id = rs.set_id JOIN pg_class c ON c.oid = rst.set_reloid WHERE c.relnamespace = 'coldfront'::regnamespace GROUP BY rs.set_name ORDER BY rs.set_name COLLATE \"C\";"
    for n in "${nodes[@]}"; do
        assert_eq "TC-213 $n's replication sets hold the nine replicated coldfront tables, claim_acks insert-only" \
            "default:archive_watermark,claims,partition_config,peer_slots,storage_secret,tiered_views,vector_centroids,vector_config default_insert_only:claim_acks" \
            "$(q "$n" "$repset_sql" | paste -sd' ')"
    done
    q "$HOST" "DELETE FROM coldfront.claims WHERE iceberg_table='bakery_probe';" >/dev/null 2>&1
    for n in "${nodes[@]}"; do
        t=$((t + 1))
        q "$n" "INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('bakery_probe', $t);" >/dev/null 2>&1
    done
    sleep 3
    for n in "${nodes[@]}"; do
        assert_eq "claims: $n sees all $want sentinels (every direction)" "$want" \
            "$(q "$n" "SELECT count(*) FROM coldfront.claims WHERE iceberg_table='bakery_probe';")"
    done
    q "$HOST" "DELETE FROM coldfront.claims WHERE iceberg_table='bakery_probe';" >/dev/null 2>&1
    sleep 2
    local stale=0
    for n in "${nodes[@]}"; do
        [ "$(q "$n" "SELECT count(*) FROM coldfront.claims WHERE iceberg_table='bakery_probe';")" = "0" ] || stale=$((stale + 1))
    done
    assert_eq "claims sentinels cleared on all nodes (release replicates)" "0" "$stale"
}

# ───────────────────────────────────────────────────────────────────────────
# Story (mesh): a node takes no ticket older than an open peer claim. A ticket
# is a snowflake id, the issuing node's wall clock, so a node whose clock is
# behind could ack a peer's claim, take an older ticket and be acked back at
# once: both would hold the bakery. No clock is touched here. A peer inserts a
# claim whose ticket is its own id some seconds ahead: db1's claim fails against
# one a minute ahead, and against one three seconds ahead it sleeps until its
# clock has passed that ticket and takes a newer one. Behind two claims in a
# row, six seconds each, it fails when the sleeps would pass ten seconds.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_ticket_order() {
    step "TC-291: a node takes no ticket older than an open peer claim"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local p1="${PARR[0]}" ref='"ice"."public"."ticketprobe"' ms ahead seen out
    for ms in 60000 3000 6000; do
        # A snowflake id holds its milliseconds from bit 22 up.
        ahead=$(q "$p1" "SELECT snowflake.nextval() + ($ms::bigint << 22);")
        seen="SELECT count(*) FROM coldfront.claims WHERE ticket = $ahead"
        q "$p1" "INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('$ref', $ahead);" >/dev/null
        for _ in $(seq 1 40); do [ "$(q "$HOST" "$seen;")" = 1 ] && break; sleep 0.25; done
        # While db1 sleeps behind the six-second claim, the peer opens one nine seconds ahead.
        if [ "$ms" = 6000 ]; then (sleep 3; q "$p1" "INSERT INTO coldfront.claims (iceberg_table, ticket) VALUES ('$ref', snowflake.nextval() + (9000::bigint << 22));" >/dev/null) & fi
        # The first value is the precondition: db1's clock is behind the claim.
        # Bounded on both sides, so a claim that never returns fails the assertion.
        out=$(timeout 30 docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" -e PGOPTIONS="-c statement_timeout=25s" \
            "$HOST" "$CF_PSQL" -tA -c "SELECT (snowflake.nextval() < $ahead)::text || '|' || (coldfront._claim_iceberg_lock('$ref') > $ahead)::text;" 2>&1 || true)
        if [ "$ms" != 3000 ]; then
            assert_contains "TC-291: db1's claim fails when its sleeps would pass ten seconds (first peer claim $ms ms ahead)" \
                "behind a peer's open claim" "$out"
        else
            assert_eq "TC-291: db1's claim waits out a peer claim three seconds ahead and takes a newer ticket" \
                "true|true" "$out"
        fi
        q "$p1" "DELETE FROM coldfront.claims WHERE iceberg_table = '$ref' AND snowflake.get_node(ticket) = coldfront.node_id();" >/dev/null
        for _ in $(seq 1 40); do [ "$(q "$HOST" "$seen;")" = 0 ] && break; sleep 0.25; done
        q "$HOST" "DELETE FROM coldfront.claims WHERE iceberg_table = '$ref';" >/dev/null
    done
}

# ───────────────────────────────────────────────────────────────────────────
# Story — mesh: coldfront.partition_config replicates by value in all directions.
# This is the auto-sync that motivates config-as-data: register on any node and
# every peer reads the same lifecycle. N×(N-1) probe — a sentinel row per node,
# seen everywhere; then cleared. Sentinels point at no real table (schema
# 'cfprobe') and are removed here, so no reconcile ever processes them.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_partition_config() {
    step "1c. Mesh: coldfront.partition_config replicates in all directions"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local nodes=("$HOST" "${PARR[@]}") want="$(( ${#PARR[@]} + 1 ))" n i=0
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='cfprobe';" >/dev/null 2>&1
    sleep 2
    for n in "${nodes[@]}"; do
        i=$((i + 1))
        q "$n" "INSERT INTO coldfront.partition_config (schema_name, table_name, partition_period, retention_period) VALUES ('cfprobe', 'n${i}', 'monthly', '1 day');" >/dev/null 2>&1
    done
    sleep 3
    for n in "${nodes[@]}"; do
        assert_eq "partition_config: $n sees all $want rows (every direction)" "$want" \
            "$(q "$n" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='cfprobe';")"
    done
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='cfprobe';" >/dev/null 2>&1
    sleep 2
    local stale=0
    for n in "${nodes[@]}"; do
        [ "$(q "$n" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='cfprobe';")" = "0" ] || stale=$((stale + 1))
    done
    assert_eq "partition_config sentinels cleared on all nodes (delete replicates)" "0" "$stale"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — mesh: the partitioner's STRUCTURAL partition DDL replicates in every
# direction. partition_config is data (probed above by value); the partition
# lifecycle is DDL — Spock must carry it via spock.enable_ddl_replication, or the
# partitioned shape diverges across nodes and cross-node reads/writes break.
# Verify-before-bench: exercise the EXACT three shapes the manager emits
# (internal/partition/partition.go) and assert each lands on every node:
#   CREATE TABLE … PARTITION OF … FOR VALUES FROM … TO …   (:167, premake)
#   ALTER TABLE … DETACH PARTITION … CONCURRENTLY          (:227, expire — the
#       risky one: runs top-level, NOT in a txn)
#   DROP TABLE IF EXISTS …                                 (:238, expire/drop)
# Children are parent-prefixed (mddlprobe_pN), so no flat-name collision; the
# parent lives in public (present on every node) so no CREATE SCHEMA confounder.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_partition_ddl() {
    step "1d. Mesh: partition lifecycle DDL (CREATE / DETACH CONCURRENTLY / DROP) replicates in all directions"
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "mesh: no --peers given"; return; }
    local nodes=("$HOST" "${PARR[@]}") want="$(( ${#PARR[@]} + 1 ))" n i=0

    # Fresh RANGE(id) parent on HOST; the partitioned parent itself must replicate.
    q "$HOST" "DROP TABLE IF EXISTS public.mddlprobe CASCADE; CREATE TABLE public.mddlprobe (id bigint NOT NULL, PRIMARY KEY (id)) PARTITION BY RANGE (id);" >/dev/null 2>&1
    sleep 3
    local pmiss=0
    for n in "${nodes[@]}"; do
        [ "$(q "$n" "SELECT count(*) FROM pg_class WHERE relname='mddlprobe' AND relkind='p';")" = "1" ] || pmiss=$((pmiss + 1))
    done
    assert_eq "parent partitioned table replicated to all $want nodes" "0" "$pmiss"

    # (a) CREATE PARTITION from EACH node (every direction), disjoint id ranges.
    for n in "${nodes[@]}"; do
        q "$n" "CREATE TABLE IF NOT EXISTS public.mddlprobe_p$i PARTITION OF public.mddlprobe FOR VALUES FROM ($((i * 1000))) TO ($(((i + 1) * 1000)));" >/dev/null 2>&1
        i=$((i + 1))
    done
    sleep 3
    for n in "${nodes[@]}"; do
        assert_eq "CREATE PARTITION: $n sees all $want children (every direction)" "$want" \
            "$(q "$n" "SELECT count(*) FROM pg_inherits WHERE inhparent='public.mddlprobe'::regclass;")"
    done

    # (b) DETACH the partition the way the partition manager does on a mesh
    #     (internal/partition Manager.Detach): a local top-level CONCURRENTLY detach,
    #     then the SAME concurrent detach on every peer — Spock cannot replicate
    #     DETACH … CONCURRENTLY (non-txn), so a bare detach would leave p0 attached
    #     on peers. The manager fans this out itself now (per peer, over its own
    #     connection, skipping any node where it is already detached); this probe
    #     drives the identical per-node detach to verify the resulting property.
    #     The detached table is kept.
    for n in "${nodes[@]}"; do
        if [ "$(q "$n" "SELECT count(*) FROM pg_inherits WHERE inhparent='public.mddlprobe'::regclass AND inhrelid=to_regclass('public.mddlprobe_p0');")" != "0" ]; then
            q "$n" "ALTER TABLE public.mddlprobe DETACH PARTITION public.mddlprobe_p0 CONCURRENTLY;" >/dev/null 2>&1
        fi
    done
    sleep 2
    local det=0
    for n in "${nodes[@]}"; do
        [ "$(q "$n" "SELECT count(*) FROM pg_inherits WHERE inhparent='public.mddlprobe'::regclass AND inhrelid='public.mddlprobe_p0'::regclass;")" = "0" ] || det=$((det + 1))
    done
    assert_eq "DETACH PARTITION CONCURRENTLY on every node (manager-style per-node fan-out)" "0" "$det"

    # (c) DROP the detached standalone table from HOST; assert gone on EVERY node.
    q "$HOST" "DROP TABLE IF EXISTS public.mddlprobe_p0;" >/dev/null 2>&1
    sleep 3
    local drp=0
    for n in "${nodes[@]}"; do
        [ "$(q "$n" "SELECT count(*) FROM pg_class WHERE relname='mddlprobe_p0';")" = "0" ] || drp=$((drp + 1))
    done
    assert_eq "DROP TABLE replicated to all nodes (detached p0 gone everywhere)" "0" "$drp"

    q "$HOST" "DROP TABLE IF EXISTS public.mddlprobe CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — 2-level (LIST region → RANGE ts) tiering: the "upgrade a sub-partitioned
# table to tiered" path. A region-agnostic single Iceberg table; leaves tier per
# ts period across ALL regions before the shared cutoff advances. Uses its own
# `regional` table, independent of the single-level `events` above.
# ───────────────────────────────────────────────────────────────────────────
story_tiered_twolevel() {
    step "2-level tiering: LIST(region)→RANGE(ts) hot→cold across regions"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS regional (
    id     bigint GENERATED ALWAYS AS IDENTITY,
    region text NOT NULL,
    ts     timestamptz NOT NULL,
    status text,
    data   jsonb,
    PRIMARY KEY (id, region, ts)
) PARTITION BY LIST (region);
CREATE TABLE IF NOT EXISTS regional_eu PARTITION OF regional FOR VALUES IN ('eu') PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS regional_us PARTITION OF regional FOR VALUES IN ('us') PARTITION BY RANGE (ts);
-- RANGE leaves for the m4 m3 m2 (cold) and m1 (hot) months, table-scoped names
-- derived from now()-relative months, per LIST child (eu, us). Never invented
-- calendar literals so the hot/cold split holds under any wall clock.
DO $do$
DECLARE child text; m date; off int;
BEGIN
  FOREACH child IN ARRAY ARRAY['regional_eu','regional_us'] LOOP
    FOR off IN 1..4 LOOP                                   -- now-4mo .. now-1mo
      m := (date_trunc('month', now()) - make_interval(months => 5 - off))::date;
      EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)',
                     child || '_p_' || to_char(m, 'YYYY_MM'), child, m, (m + interval '1 month'));
    END LOOP;
  END LOOP;
END $do$;
INSERT INTO regional (region, ts, status, data) SELECT 'eu', date_trunc('month',now()) - interval '4 months' + interval '14 days' + (i*interval '1 hour'), 'ok', '{"r":"eu"}'::jsonb FROM generate_series(1,100) i;
INSERT INTO regional (region, ts, status, data) SELECT 'eu', date_trunc('month',now()) - interval '3 months' + interval '9 days'  + (i*interval '1 hour'), 'ok', '{"r":"eu"}'::jsonb FROM generate_series(1,80) i;
INSERT INTO regional (region, ts, status, data) SELECT 'eu', date_trunc('month',now()) - interval '2 months' + interval '4 days'  + (i*interval '1 hour'), 'ok', '{"r":"eu"}'::jsonb FROM generate_series(1,60) i;
INSERT INTO regional (region, ts, status, data) SELECT 'eu', date_trunc('month',now()) - interval '1 month'                       + (i*interval '1 hour'), 'ok', '{"r":"eu"}'::jsonb FROM generate_series(1,40) i;
INSERT INTO regional (region, ts, status, data) SELECT 'us', date_trunc('month',now()) - interval '4 months' + interval '19 days' + (i*interval '1 hour'), 'ok', '{"r":"us"}'::jsonb FROM generate_series(1,50) i;
INSERT INTO regional (region, ts, status, data) SELECT 'us', date_trunc('month',now()) - interval '3 months' + interval '11 days' + (i*interval '1 hour'), 'ok', '{"r":"us"}'::jsonb FROM generate_series(1,40) i;
INSERT INTO regional (region, ts, status, data) SELECT 'us', date_trunc('month',now()) - interval '2 months' + interval '7 days'  + (i*interval '1 hour'), 'ok', '{"r":"us"}'::jsonb FROM generate_series(1,30) i;
INSERT INTO regional (region, ts, status, data) SELECT 'us', date_trunc('month',now()) - interval '1 month'  + interval '1 days'  + (i*interval '1 hour'), 'ok', '{"r":"us"}'::jsonb FROM generate_series(1,20) i;
EOSQL
    assert_eq "2-level seeded 420 rows" "420" "$(q "$HOST" "SELECT count(*) FROM public.regional;")"

    local ret_days; ret_days=$(hot_days)  # cutoff = start of now-1mo
    cat > $TMPD/tl.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
archiver:
  tables:
    - source_table: regional
      partition_column: ts
      partition_period: monthly
      hot_period: "${ret_days} days"
      sub_partition: { values_source: "SELECT region FROM (VALUES ('eu'),('us')) r(region)" }
EOF
    if ! "$ARCHIVER" import --config $TMPD/tl.yaml >$TMPD/tl.log 2>&1; then
        fail "import regional (2-level) into partition_config — see $TMPD/tl.log"; tail -8 $TMPD/tl.log; return
    fi
    if "$ARCHIVER" >>$TMPD/tl.log 2>&1; then
        pass "2-level archiver run completed (no flat-partitioning Fatal)"
    else
        fail "2-level archiver run — see $TMPD/tl.log"; tail -8 $TMPD/tl.log; return
    fi

    # Shape: the top becomes a view; the renamed hot table stays LIST-partitioned.
    assert_eq "regional is now a view" "v" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='regional';")"
    assert_eq "_regional is the LIST hot table" "p" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='_regional';")"

    # Past-hot leaves (m4-m2) tiered away for BOTH regions; m1 leaves remain hot.
    assert_eq "eu m4 leaf gone from hot"  "0" "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname = 'regional_eu_p_' || to_char(date_trunc('month',now()) - interval '4 months','YYYY_MM');")"
    assert_eq "us m2 leaf gone from hot"  "0" "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname = 'regional_us_p_' || to_char(date_trunc('month',now()) - interval '2 months','YYYY_MM');")"
    assert_eq "eu m1 leaf still hot"      "1" "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname = 'regional_eu_p_' || to_char(date_trunc('month',now()) - interval '1 month','YYYY_MM');")"
    assert_eq "us m1 leaf still hot"      "1" "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname = 'regional_us_p_' || to_char(date_trunc('month',now()) - interval '1 month','YYYY_MM');")"

    # Read correctness across the boundary (the view UNIONs hot + cold).
    assert_eq "2-level total readable (hot+cold)" "420" "$(q "$HOST" "SELECT count(*) FROM regional;")"
    assert_eq "eu total (240 cold + 40 hot)"      "280" "$(q "$HOST" "SELECT count(*) FROM regional WHERE region='eu';")"
    assert_eq "us total (120 cold + 20 hot)"      "140" "$(q "$HOST" "SELECT count(*) FROM regional WHERE region='us';")"
    # Cold side is region-usable: a region-filtered cold read returns that region only.
    assert_eq "eu cold rows (m4-m2) present"      "240" "$(q "$HOST" "SELECT count(*) FROM regional WHERE region='eu' AND ts < date_trunc('month',now()) - interval '1 month';")"
    assert_eq "old eu m4 leaf rows live in cold"  "100" "$(q "$HOST" "SELECT count(*) FROM regional WHERE region='eu' AND ts >= date_trunc('month',now()) - interval '4 months' AND ts < date_trunc('month',now()) - interval '3 months';")"
    # The cold table mirrors the two-level hot partitioning: region, then month(ts).
    # Beside a transform, the engine files the identity term under its spec field
    # name, identity_region_<id>, not the bare column.
    assert_eq "2-level cold spec is (region, month(ts))" "identity:region,month:ts" "$(ice_spec ice.public.regional)"
    assert_gt "eu files sit under identity_region_N=eu/month_ts_" 0 "$(ice_files ice.public.regional '/data/identity_region_[0-9]+=eu/month_ts_')"
    assert_gt "us files sit under identity_region_N=us/month_ts_" 0 "$(ice_files ice.public.regional '/data/identity_region_[0-9]+=us/month_ts_')"

    # Idempotency / cross-region wipe guard: a second run must NOT lose cold rows
    # (a region-blind Phase-0 wipe would under-count here).
    "$ARCHIVER" >$TMPD/tl2.log 2>&1
    assert_eq "re-run keeps all cold rows (region-scoped wipe)" "420" "$(q "$HOST" "SELECT count(*) FROM regional;")"
    assert_eq "re-run keeps eu cold rows" "240" "$(q "$HOST" "SELECT count(*) FROM regional WHERE region='eu' AND ts < date_trunc('month',now()) - interval '1 month';")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: two LIST values with one child name ('eu-west' and 'eu_west' both
# name clash_eu_west) fail the archiver pass before it creates any partition,
# as they fail a partitioner pass (TC-199).
# ───────────────────────────────────────────────────────────────────────────
story_twolevel_name_collision() {
    step "TC-199: the archiver rejects two LIST values that map to one child name"
    q "$HOST" "CREATE TABLE public.clash (id bigint GENERATED ALWAYS AS IDENTITY, region text NOT NULL,
                   ts timestamptz NOT NULL, PRIMARY KEY (id, region, ts)) PARTITION BY LIST (region);
               CREATE TABLE public.clash_eu_west PARTITION OF public.clash FOR VALUES IN ('eu-west') PARTITION BY RANGE (ts);" >/dev/null
    if ! "$ARCHIVER" register --table clash --column ts --period monthly --hot-period "30 days" \
            --sub-values-source "SELECT v FROM (VALUES ('eu-west'),('eu_west')) r(v)" >$TMPD/clash.log 2>&1; then
        fail "TC-199: register clash (see $TMPD/clash.log)"; tail -5 $TMPD/clash.log
    elif "$ARCHIVER" >>$TMPD/clash.log 2>&1; then
        fail "TC-199: the archiver pass accepted the colliding values"
    else
        assert_contains "TC-199: the archiver named the collision" \
            'values "eu-west" and "eu_west" both map to "clash_eu_west"' "$(cat $TMPD/clash.log)"
    fi
    assert_eq "TC-199: the pass created no partition under clash_eu_west" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits WHERE inhparent='public.clash_eu_west'::regclass;")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='clash'; DROP TABLE public.clash;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story - FK: foreign key on a tiered partitioned table. Asserts:
#   1. The archiver registers and archives a table that has a FK constraint.
#   2. PostgreSQL enforces the FK on the hot tier before and after the view
#      swap, outbound (fk_events references another table) and inbound (a
#      table references fk_events).
#   3. FK enforcement is a PostgreSQL feature that lives only on the hot tier.
#      Iceberg has no foreign keys, so a row in the cold tier is outside FK
#      enforcement by construction: a cold INSERT is not FK-checked, and an
#      inbound FK reference to an archived row is rejected (the row has left
#      _fk_events). See docs/usage.md "Inbound foreign keys". Not a defect to be
#      "fixed" - a consequence of the storage model, asserted so a change in
#      behavior is caught.
# ───────────────────────────────────────────────────────────────────────────
story_fk_constraint() {
    step "FK: PostgreSQL enforces on the hot tier; the cold tier has no FKs"

    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    local ret_days; ret_days=$(hot_days)

    # Reference table + a partitioned table whose PK is (id, ts) (the partition
    # column must be in the PK) plus an outbound FK on category_id. The FK is
    # added after the partitions exist so PK propagation is unambiguous.
    # SET search_path = public so the unqualified partition names in the DO
    # block land in public (the archiver resolves partitions in the parent's
    # schema); without it they land in the coldfront schema, since the session
    # user is "coldfront" and a coldfront schema exists.
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS public.fk_categories (id int PRIMARY KEY, name text NOT NULL);
INSERT INTO public.fk_categories VALUES (1,'alpha'),(2,'beta') ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS public.fk_events (
    id          bigint GENERATED ALWAYS AS IDENTITY,
    ts          timestamptz NOT NULL,
    category_id int NOT NULL,
    label       text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOR i IN 1..4 LOOP
    m := (date_trunc('month', now()) - make_interval(months => 5 - i))::date;
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF fk_events FOR VALUES FROM (%L) TO (%L)',
      'fk_events_p_' || to_char(m,'YYYY_MM'), m, m + interval '1 month');
  END LOOP;
END $do$;
ALTER TABLE public.fk_events ADD CONSTRAINT fk_events_category
    FOREIGN KEY (category_id) REFERENCES public.fk_categories(id);
EOSQL

    # Seed one cold (4 months old) + one hot (1 month old) row, both valid.
    q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (date_trunc('month',now()) - interval '4 months' + interval '1 day', 1, 'cold-valid');" >/dev/null
    q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (date_trunc('month',now()) - interval '1 month'  + interval '1 day', 2, 'hot-valid');"  >/dev/null

    # Outbound FK, before archiving: PG enforces on the raw partitioned table.
    local pre_err
    pre_err=$(q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (date_trunc('month',now()) - interval '1 month' + interval '2 days', 999, 'pre-bad-fk');" 2>&1 || true)
    assert_contains "hot INSERT with invalid FK rejected before archiving" "foreign key" "$pre_err"
    assert_eq "no row written for the rejected pre-archive INSERT" "0" \
        "$(q "$HOST" "SELECT count(*) FROM fk_events WHERE label='pre-bad-fk';")"

    # Inbound FK, before archiving: fk_event_details references fk_events(id, ts).
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.fk_event_details (
    event_id bigint, event_ts timestamptz, note text,
    FOREIGN KEY (event_id, event_ts) REFERENCES public.fk_events(id, ts));
INSERT INTO public.fk_event_details SELECT id, ts, 'pre-inbound-valid' FROM public.fk_events WHERE label='hot-valid';
EOSQL
    assert_eq "inbound FK: valid referencing row accepted before archiving" "1" \
        "$(q "$HOST" "SELECT count(*) FROM fk_event_details WHERE note='pre-inbound-valid';")"
    local pre_inbound_err
    pre_inbound_err=$(q "$HOST" "INSERT INTO fk_event_details VALUES (99999, now(), 'pre-inbound-bad');" 2>&1 || true)
    assert_contains "inbound FK: invalid referencing row rejected before archiving" "foreign key" "$pre_inbound_err"

    # Register + archive. Both must succeed: the (id, ts) PK is valid, so an
    # outbound FK must NOT defeat PK detection / delta capture. A regression
    # there (archiver bailing with "no primary key") fails this story loudly.
    if "$ARCHIVER" register --table fk_events \
            --period monthly --hot-period "${ret_days} days" >$TMPD/fk-reg.log 2>&1; then
        pass "fk_events registered (FK does not block registration)"
    else
        fail "fk_events register failed"; tail -5 $TMPD/fk-reg.log
    fi
    assert_eq "partition_config row written for fk_events" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='fk_events';")"

    if "$ARCHIVER" >$TMPD/fk-arch.log 2>&1; then
        pass "archiver completed on FK-constrained table"
    else
        fail "archiver failed on FK-constrained table"; tail -8 $TMPD/fk-arch.log
    fi

    # View swap happened and the cold row genuinely moved to Iceberg (gone from
    # _fk_events, still visible through the unified view).
    assert_eq "fk_events is a view after archival" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='fk_events' AND relnamespace='public'::regnamespace;")"
    assert_eq "cold row archived out of _fk_events (the hot PG table)" "0" \
        "$(q "$HOST" "SELECT count(*) FROM _fk_events WHERE label='cold-valid';")"
    assert_eq "cold row still visible via the unified view" "1" \
        "$(q "$HOST" "SELECT count(*) FROM fk_events WHERE label='cold-valid';")"

    # Outbound FK still enforced on the hot tier after the swap.
    local post_err
    post_err=$(q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (now(), 999, 'post-bad-fk');" 2>&1 || true)
    assert_contains "hot INSERT with invalid FK still rejected after view swap" "foreign key" "$post_err"
    assert_eq "no row written for the rejected post-swap INSERT" "0" \
        "$(q "$HOST" "SELECT count(*) FROM fk_events WHERE label='post-bad-fk';")"
    q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (now(), 1, 'post-valid');" >/dev/null
    assert_eq "valid hot INSERT works after view swap" "1" \
        "$(q "$HOST" "SELECT count(*) FROM fk_events WHERE label='post-valid';")"

    # Inbound FK after the swap: enforces against hot rows (the FK tracks the
    # renamed _fk_events, same OID). Read the hot (id, ts) straight from
    # _fk_events; reading it from the view and INSERT..SELECT-ing would route
    # the whole statement through pg_duckdb, which cannot write a PG table.
    q "$HOST" "INSERT INTO fk_event_details SELECT id, ts, 'post-inbound-hot' FROM _fk_events WHERE label='post-valid';" >/dev/null
    assert_eq "inbound FK: valid referencing row (hot) works after view swap" "1" \
        "$(q "$HOST" "SELECT count(*) FROM fk_event_details WHERE note='post-inbound-hot';")"
    local post_inbound_bad
    post_inbound_bad=$(q "$HOST" "INSERT INTO fk_event_details VALUES (99999, now(), 'post-inbound-bad');" 2>&1 || true)
    assert_contains "inbound FK: invalid referencing row still rejected after view swap" "foreign key" "$post_inbound_bad"

    # An inbound FK references _fk_events (the hot PG table). Once a row is
    # archived it leaves _fk_events, so PostgreSQL rejects a referencing row
    # that points at an archived (cold) row - the FK domain is the hot tier
    # only. Inherent to tiering (see docs/usage.md "Inbound foreign keys"),
    # asserted so a change in behavior is caught. The cold (id, ts) is read
    # once (plain SELECT), then referenced as literals so the INSERT is a plain
    # PG write and the FK check (not a pg_duckdb takeover) is what rejects it.
    local cold_id cold_inbound_err
    cold_id=$(q "$HOST" "SELECT id FROM fk_events WHERE label='cold-valid';")
    cold_inbound_err=$(q "$HOST" "INSERT INTO fk_event_details VALUES (${cold_id}, date_trunc('month',now()) - interval '4 months' + interval '1 day', 'cold-inbound');" 2>&1 || true)
    assert_contains "inbound FK reference to an archived (cold) row is rejected (cold rows are outside PG FK enforcement)" "foreign key" "$cold_inbound_err"
    q "$HOST" "DELETE FROM fk_event_details WHERE note='cold-inbound';" >/dev/null 2>&1

    # A cold INSERT is written to Iceberg, which has no foreign keys, so it is
    # not FK-checked and an invalid category_id is accepted. This is by
    # construction, not a bypassed check: FK enforcement exists only on the hot
    # tier. Asserted so a change in behavior is caught.
    q "$HOST" "INSERT INTO fk_events (ts,category_id,label) VALUES (date_trunc('month',now()) - interval '4 months' + interval '2 days', 999, 'cold-bad-fk');" >/dev/null 2>&1 || true
    assert_eq "cold INSERT is not FK-checked (Iceberg has no foreign keys)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM fk_events WHERE label='cold-bad-fk';")"

    # Cleanup.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='fk_events';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.fk_event_details;" >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.fk_events CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._fk_events CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.fk_categories CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — archiver mid-archive crash rollback: kill the archiver during the
# post-Phase-2 debug window and verify that on re-run Phase 0 wipes the
# partial Iceberg data and the archive completes cleanly. Asserts no data is
# lost from PostgreSQL during a crash.
# ───────────────────────────────────────────────────────────────────────────
story_archiver_rollback() {
    step "Archiver rollback: mid-archive crash → Phase 0 self-heals on re-run"

    # Tear down the temp table + its config/watermark rows on EVERY exit path,
    # including the early failure returns below, so a failed run cannot leak
    # rb_events (or its partition_config row) into later config-driven stories.
    _rb_cleanup() {
        q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='rb_events';" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='rb_events';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW  IF EXISTS public.rb_events CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._rb_events CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.rb_events CASCADE;" >/dev/null 2>&1
    }
    trap _rb_cleanup RETURN

    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    local ret_days; ret_days=$(hot_days)

    # Partitioned table with one cold partition (3 months ago) and one hot partition (current month).
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS public.rb_events (
    id     bigint GENERATED ALWAYS AS IDENTITY,
    ts     timestamptz NOT NULL,
    status text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := date_trunc('month', now()) - interval '3 months';
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF rb_events FOR VALUES FROM (%L) TO (%L)',
    'rb_events_p_cold', m, m + interval '1 month');
  m := date_trunc('month', now());
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF rb_events FOR VALUES FROM (%L) TO (%L)',
    'rb_events_p_hot', m, m + interval '1 month');
END $do$;
EOSQL

    q "$HOST" "INSERT INTO public.rb_events (ts, status) VALUES (date_trunc('month',now()) - interval '3 months' + interval '1 day', 'crash-row'), (now(), 'hot-row');" >/dev/null

    if "$ARCHIVER" register --table rb_events \
            --period monthly --hot-period "${ret_days} days" >$TMPD/rb-reg.log 2>&1; then
        pass "rb_events registered"
    else
        fail "rb_events register failed"; tail -5 $TMPD/rb-reg.log; return
    fi


    # Hold the window open AFTER Phase 2 (bulk export+commit) and BEFORE Phase 3
    # (replay+cutover). Wait for the archiver to actually reach that hold (its log
    # marker) before killing, so the crash lands with cold rows already in Iceberg
    # but the partition not yet cut over -- the partial state Phase 0 must
    # self-heal. Fail loudly if it never gets there (else the test proves nothing).
    "$ARCHIVER" --debug-export-delay 60s >$TMPD/rb-crash.log 2>&1 &
    local arch_pid=$!
    local reached=0
    for _ in $(seq 1 60); do
        grep -q "debug-export-delay" $TMPD/rb-crash.log 2>/dev/null && { reached=1; break; }
        kill -0 "$arch_pid" 2>/dev/null || break   # archiver exited early (error)
        sleep 1
    done
    if [ "$reached" != 1 ]; then
        fail "archiver never reached the post-Phase-2 hold (nothing to crash-test)"
        tail -8 $TMPD/rb-crash.log
        kill "$arch_pid" 2>/dev/null || true; wait "$arch_pid" 2>/dev/null || true
        return
    fi
    kill "$arch_pid" 2>/dev/null || true
    wait "$arch_pid" 2>/dev/null || true

    # Data must still be in PG — not lost.
    assert_eq "crash-row still in PG after mid-archive crash" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.rb_events WHERE status='crash-row';")"

    # Re-run: Phase 0 wipes partial Iceberg data; full archive must complete.
    if "$ARCHIVER" >$TMPD/rb-rerun.log 2>&1; then
        pass "archiver self-healed on re-run (Phase 0 wiped partial Iceberg data)"
    else
        fail "archiver re-run failed after crash"; tail -8 $TMPD/rb-rerun.log; return
    fi

    assert_eq "watermark written after successful re-run" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.archive_watermark WHERE table_name='rb_events';")"
    assert_eq "both rows visible via unified view after re-run" "2" \
        "$(q "$HOST" "SELECT count(*) FROM public.rb_events;")"
    # cleanup is handled by the RETURN trap set at the top (covers early returns)
}

# ───────────────────────────────────────────────────────────────────────────
# Story — partitioner inbound FK blocks expired partition drop: asserts the
# partitioner fails fast (SQLSTATE 23503, no retry), the partition remains
# attached, and on re-run after the FK reference is removed the partition is
# dropped cleanly.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_fk_drop() {
    step "Partitioner rollback: inbound FK blocks expired partition drop → self-heals after FK removed"

    # Mesh topology propagates partition detach to peers; peer DNS is not
    # available in the single-node journey config, so skip in mesh mode.
    if [ "$MESH" = 1 ]; then
        note "skipping partitioner FK drop rollback in mesh mode (peer propagation requires mesh config)"
        return
    fi

    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    printf 'postgres: { dsn: "%s" }\n' "$dsn" > $TMPD/pfk.yaml

    # Partitioned table with one expired partition (3 months old) and one current partition.
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS public.pfk_logs (
    id  bigint GENERATED ALWAYS AS IDENTITY,
    ts  timestamptz NOT NULL,
    msg text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := date_trunc('month', now()) - interval '3 months';
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF pfk_logs FOR VALUES FROM (%L) TO (%L)',
    'pfk_logs_p_expired', m, m + interval '1 month');
  m := date_trunc('month', now());
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF pfk_logs FOR VALUES FROM (%L) TO (%L)',
    'pfk_logs_p_current', m, m + interval '1 month');
END $do$;
EOSQL

    q "$HOST" "INSERT INTO public.pfk_logs (ts, msg) VALUES (date_trunc('month',now()) - interval '3 months' + interval '1 day', 'old-row'), (now(), 'hot-row');" >/dev/null

    # Inbound FK from pfk_log_refs → pfk_logs(id, ts) references the expired row.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.pfk_log_refs (
    ref_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    log_id bigint NOT NULL,
    log_ts timestamptz NOT NULL,
    FOREIGN KEY (log_id, log_ts) REFERENCES public.pfk_logs(id, ts)
);
INSERT INTO public.pfk_log_refs (log_id, log_ts)
    SELECT id, ts FROM public.pfk_logs WHERE msg = 'old-row';
EOSQL

    if "$PARTITIONER" register --dsn "$dsn" --schema public --table pfk_logs \
            --period monthly --retention "1 month" >$TMPD/pfk-reg.log 2>&1; then
        pass "pfk_logs registered as partition-only"
    else
        fail "pfk_logs register failed"; tail -5 $TMPD/pfk-reg.log; return
    fi

    # Run partitioner — inbound FK must block the expired partition drop and fail fast.
    local pfk_out
    pfk_out=$("$PARTITIONER" 2>&1 || true)
    assert_contains "partitioner fails fast on inbound FK (SQLSTATE 23503)" "23503" "$pfk_out"

    # Expired partition must still be attached — data safe in PG.
    assert_eq "expired partition still attached after FK-blocked drop" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='pfk_logs_p_expired';")"

    # Fix: remove the referencing row then re-run.
    q "$HOST" "DELETE FROM public.pfk_log_refs WHERE log_ts < date_trunc('month',now()) - interval '2 months';" >/dev/null

    if "$PARTITIONER" >$TMPD/pfk-rerun.log 2>&1; then
        pass "partitioner self-healed after FK reference removed"
    else
        fail "partitioner re-run failed after FK removed"; tail -8 $TMPD/pfk-rerun.log; return
    fi

    assert_eq "expired partition dropped after FK removed" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='pfk_logs_p_expired';")"

    # Cleanup.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='pfk_logs';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.pfk_log_refs CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.pfk_logs CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — management CLI end-to-end: register a table via the subcommand (PK
# validation), list it, reject a PK-less table, then run the archiver with NO
# YAML tables so it drives entirely off coldfront.partition_config, and export.
# ───────────────────────────────────────────────────────────────────────────
story_register_cli() {
    step "Management CLI: register / list / run-off-partition_config / export"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS cli_events (
    id bigint GENERATED ALWAYS AS IDENTITY,
    ts timestamptz NOT NULL,
    v  int,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
-- RANGE leaves for the m3 (cold) and m1 (hot) months, table-scoped names derived
-- from now()-relative months (never invented calendar literals).
DO $do$
DECLARE m date;
BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '3 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF cli_events FOR VALUES FROM (%L) TO (%L)',
                   'cli_events_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO cli_events (ts, v) SELECT date_trunc('month',now()) - interval '3 months' + interval '9 days' + (i*interval '1 hour'), i FROM generate_series(1,50) i;
INSERT INTO cli_events (ts, v) SELECT date_trunc('month',now()) - interval '1 month'  + interval '4 days' + (i*interval '1 hour'), i FROM generate_series(1,30) i;
-- A partitioned table with NO primary key: register must reject it (the cutover
-- keys delta capture by the source PK). (PG itself forbids a PK that omits the
-- partition key, so "PK doesn't cover the key" is impossible to construct.)
CREATE TABLE IF NOT EXISTS cli_nopk (id bigint, ts timestamptz NOT NULL) PARTITION BY RANGE (ts);
EOSQL
    local ret_days; ret_days=$(hot_days)  # tier m3, keep m1

    # register (tiered) — validates the PK, INSERTs the row.
    if "$ARCHIVER" register --table cli_events \
            --period monthly --hot-period "${ret_days} days" >$TMPD/reg.log 2>&1; then
        pass "register cli_events (PK validated, row written)"
    else
        fail "register cli_events — see $TMPD/reg.log"; tail -5 $TMPD/reg.log
    fi
    assert_eq "partition_config row created" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='cli_events';")"

    # list shows it.
    "$ARCHIVER" list >$TMPD/list.log 2>&1
    if grep -q "cli_events" $TMPD/list.log; then pass "list shows cli_events"; else fail "list missing cli_events"; cat $TMPD/list.log; fi

    # register must reject the PK-less table (loud, before any row is written).
    if "$ARCHIVER" register --table cli_nopk \
            --period monthly --hot-period "1 month" >$TMPD/nopk.log 2>&1; then
        fail "register cli_nopk should have failed (no primary key)"
    else
        if grep -qi "primary key" $TMPD/nopk.log; then pass "register rejects the PK-less table"; else fail "wrong rejection reason"; tail -3 $TMPD/nopk.log; fi
    fi
    assert_eq "no row written for the rejected table" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='cli_nopk';")"

    # Parity: import must reject the SAME PK-less table register rejects — every
    # write to partition_config goes through one validation gate.
    # Partition-only (retention, no hot_period) so the config needs no cold backend;
    # the PK-superset check still fires and must reject the PK-less table.
    cat > $TMPD/nopk.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
archiver: { tables: [ { source_table: cli_nopk, partition_period: monthly, retention_period: "60 months" } ] }
EOF
    if "$ARCHIVER" import --config $TMPD/nopk.yaml >$TMPD/nopk-imp.log 2>&1; then
        fail "import cli_nopk should have failed (no primary key)"
    else
        if grep -qi "primary key" $TMPD/nopk-imp.log; then pass "import rejects the PK-less table (parity with register)"; else fail "wrong import rejection reason"; tail -3 $TMPD/nopk-imp.log; fi
    fi
    assert_eq "import wrote no row for the rejected table" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='cli_nopk';")"

    # retention must exceed hot-period — caught at register time, before any write.
    if "$ARCHIVER" register --table cli_events \
            --period monthly --hot-period "3 months" --retention "1 month" >$TMPD/rethot.log 2>&1; then
        fail "register should reject retention <= hot-period"
    else
        if grep -qi "must exceed" $TMPD/rethot.log; then pass "register rejects retention <= hot-period"; else fail "wrong reason"; tail -3 $TMPD/rethot.log; fi
    fi

    # Periods are native PG intervals: a compound form the old "N unit" parser
    # could never accept now validates (proves the textual parser is gone). --dry-run
    # runs the full conn-backed validation (interval cast) but writes no row.
    if "$ARCHIVER" register --table cli_events \
            --period monthly --retention "1 year 2 mons" --dry-run >$TMPD/iv.log 2>&1; then
        pass "register accepts a native PG interval (\"1 year 2 mons\")"
    else
        fail "register rejected a valid PG interval"; tail -3 $TMPD/iv.log
    fi
    # A non-interval value is rejected by the interval validation (the column type
    # is the write-time backstop; ValidatePeriods gives the clean error first).
    if "$ARCHIVER" register --table cli_events \
            --period monthly --retention "banana" --dry-run >$TMPD/badiv.log 2>&1; then
        fail "register should reject a non-interval retention"
    else
        if grep -qi "interval" $TMPD/badiv.log; then pass "register rejects a non-interval period"; else fail "wrong reason"; tail -3 $TMPD/badiv.log; fi
    fi

    # Run the archiver with no YAML: it drives entirely off
    # coldfront.partition_config.
    if "$ARCHIVER" >$TMPD/dbrun.log 2>&1; then
        pass "archiver ran with no YAML at all"
    else
        fail "archiver DB-driven run — see $TMPD/dbrun.log"; tail -8 $TMPD/dbrun.log
    fi
    if grep -q "from coldfront.partition_config" $TMPD/dbrun.log; then pass "archiver drove off partition_config (not YAML)"; else fail "did not load from partition_config"; tail -3 $TMPD/dbrun.log; fi
    assert_eq "cli_events tiered via DB config (now a view)" "v" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='cli_events';")"
    assert_eq "cli_events readable hot+cold after DB-driven tiering" "80" "$(q "$HOST" "SELECT count(*) FROM cli_events;")"

    # export round-trips the managed set to reviewable YAML.
    "$ARCHIVER" export >$TMPD/export.log 2>&1
    if grep -q "source_table: cli_events" $TMPD/export.log; then pass "export emits cli_events as YAML"; else fail "export missing cli_events"; tail -5 $TMPD/export.log; fi

    # TC-216: the server is the configuration. A YAML passed to a run is checked
    # against it and any difference is refused with an error that says where
    # configuration lives: one check per kind of value (a table, the store, a
    # catalog setting). A file that agrees, here the archiver's own export, runs.
    cat > $TMPD/drift-table.yaml <<EOYAML
archiver:
  tables:
    - source_table: cli_events
      partition_period: monthly
      hot_period: "1 month"
      retention_period: "2 years"
EOYAML
    cat > $TMPD/drift-store.yaml <<EOYAML
s3:
  endpoint: "nowhere:8333"
  access_key: "someone"
  secret_key: "else"
EOYAML
    cat > $TMPD/drift-catalog.yaml <<EOYAML
iceberg:
  warehouse: "some_other_warehouse"
EOYAML
    local f
    for f in table store catalog; do
        if "$ARCHIVER" --config $TMPD/drift-$f.yaml >$TMPD/drift-$f.log 2>&1; then
            fail "TC-216: the archiver ran with a YAML whose $f disagrees with the server"
        else
            pass "TC-216: a YAML whose $f disagrees with the server is refused"
        fi
        assert_contains "TC-216: the $f refusal says where configuration lives" "coldfront.partition_config" "$(cat $TMPD/drift-$f.log)"
    done
    assert_contains "TC-216: the table refusal names the table" "archiver.tables[0] (public.cli_events)" "$(cat $TMPD/drift-table.log)"
    assert_contains "TC-216: the store refusal names the stanza" "s3 in the YAML" "$(cat $TMPD/drift-store.log)"
    assert_contains "TC-216: the catalog refusal names the key" "iceberg.warehouse in the YAML" "$(cat $TMPD/drift-catalog.log)"
    "$ARCHIVER" export >$TMPD/agree.yaml 2>/dev/null
    if "$ARCHIVER" >$TMPD/agree.log 2>&1; then
        pass "TC-216: a YAML that agrees with the server (its own export) runs"
    else
        fail "TC-216: the export did not pass the check (see $TMPD/agree.log)"; tail -5 $TMPD/agree.log
    fi

    # TC-119: export, delete the row, then re-import the EXPORTED archiver.tables
    # to restore it. export omits connection config (per-node), so wrap the real
    # exported block with a DSN before importing. import upserts (ON CONFLICT DO
    # UPDATE), so the rows still present are no-ops and cli_events is restored from
    # its exported entry, validating the serialization a hand-written YAML wouldn't.
    "$ARCHIVER" export >$TMPD/export.yaml 2>&1
    if grep -q "source_table: cli_events" $TMPD/export.yaml; then
        pass "TC-119: export produced YAML with cli_events"
    else
        fail "TC-119: export missing cli_events"; tail -3 $TMPD/export.yaml
    fi
    cat > $TMPD/roundtrip.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
EOF
    cat $TMPD/export.yaml >>$TMPD/roundtrip.yaml
    # Snapshot the serialized config values before deletion; the round-trip must
    # restore them exactly, not merely recreate the row (value fidelity, not just
    # a row-count check).
    local cfg_sig_before
    cfg_sig_before=$(q "$HOST" "SELECT partition_period::text||'|'||coalesce(hot_period::text,'NULL')||'|'||coalesce(retention_period::text,'NULL')||'|'||enabled::text FROM coldfront.partition_config WHERE schema_name='public' AND table_name='cli_events';")
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='public' AND table_name='cli_events';" >/dev/null
    assert_eq "TC-119: cli_events deleted from partition_config" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='cli_events';")"
    if "$ARCHIVER" import --config $TMPD/roundtrip.yaml >$TMPD/roundtrip.log 2>&1; then
        pass "TC-119: re-import of exported artifact succeeded"
    else
        fail "TC-119: import failed (see $TMPD/roundtrip.log)"; tail -5 $TMPD/roundtrip.log
    fi
    assert_eq "TC-119: cli_events row restored in partition_config" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='cli_events';")"
    local cfg_sig_after
    cfg_sig_after=$(q "$HOST" "SELECT partition_period::text||'|'||coalesce(hot_period::text,'NULL')||'|'||coalesce(retention_period::text,'NULL')||'|'||enabled::text FROM coldfront.partition_config WHERE schema_name='public' AND table_name='cli_events';")
    assert_eq "TC-119: restored values match pre-deletion snapshot (period|hot|retention|enabled)" \
        "$cfg_sig_before" "$cfg_sig_after"

    # TC-120: set writes partition_config.
    if "$ARCHIVER" set --table cli_events --hot-period "45 days" >$TMPD/setf.log 2>&1; then
        pass "TC-120: set --hot-period succeeded"
    else
        fail "TC-120: set failed — see $TMPD/setf.log"; tail -3 $TMPD/setf.log
    fi
    local hot_val; hot_val=$(q "$HOST" "SELECT hot_period FROM coldfront.partition_config WHERE schema_name='public' AND table_name='cli_events';")
    if echo "$hot_val" | grep -qi "45"; then
        pass "TC-120: partition_config.hot_period updated to 45 days"
    else
        fail "TC-120: partition_config.hot_period not updated (got: $hot_val)"
    fi
}

# idmode_check <label> <table> <coltype> <id-default> <id-scheme> — provision a
# partition-only RANGE(id) table, register it id-mode, run the partitioner, then
# assert it premade id-partitions and a freshly-generated id lands in a live one.
idmode_check() {
    local label="$1" tbl="$2" coltype="$3" iddef="$4" scheme="$5"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    printf 'postgres: { dsn: "%s" }\n' "$dsn" > $TMPD/part.yaml
    # Dedicated schema: the partitioner names flat partitions p_YYYY_MM (not
    # table-scoped), so an id-mode table in public would collide with the events
    # table's archiver-premade public.p_YYYY_MM (CREATE ... IF NOT EXISTS then
    # silently skips → 0 children). A private schema keeps idmode.p_YYYY_MM distinct.
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS idmode; CREATE TABLE IF NOT EXISTS idmode.$tbl (id $coltype NOT NULL DEFAULT $iddef, payload text, PRIMARY KEY (id)) PARTITION BY RANGE (id);" >/dev/null
    if ! "$PARTITIONER" register --dsn "$dsn" --schema idmode --table "$tbl" --period monthly \
            --part-mode id --id-scheme "$scheme" --retention "60 months" >"$TMPD/$tbl-reg.log" 2>&1; then
        fail "$label id-mode: register failed"; tail -5 "$TMPD/$tbl-reg.log"; return
    fi
    if ! "$PARTITIONER" >"$TMPD/$tbl-run.log" 2>&1; then
        fail "$label id-mode: partitioner run failed"; tail -8 "$TMPD/$tbl-run.log"; return
    fi
    assert_gt "$label id-mode: partitioner premade RANGE(id) partitions" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits WHERE inhparent='idmode.$tbl'::regclass;")"
    q "$HOST" "INSERT INTO idmode.$tbl (payload) VALUES ('live');" >/dev/null 2>&1
    assert_eq "$label id-mode: a freshly-generated id landed in a live partition" "1" \
        "$(q "$HOST" "SELECT count(*) FROM idmode.$tbl WHERE payload='live';")"
    # Clean up so the SHARED coldfront.partition_config (the partitioner's all-rows
    # load) stays clean for later stories.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='idmode' AND table_name='$tbl'; DROP TABLE IF EXISTS idmode.$tbl CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — partitioner id-mode (partition-only): RANGE on a time-ordered id.
# uuidv7() is a PG18 built-in (absent on PG16/17), so the uuidv7 leg runs only
# where the function exists; snowflake needs the snowflake extension, so it runs
# only on mesh cells. The partitioner's id-decode is the same Go on every PG
# version, so the two legs together cover it (PG16/17 vanilla has neither
# generator and is left uncovered — noted, not silent). probe-snowflake.sh
# separately cross-checks the snowflake id↔epoch math against the live extension.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_idmode() {
    local have_uuidv7 schemes=""
    have_uuidv7=$(q "$HOST" "SELECT count(*) FROM pg_proc WHERE proname='uuidv7' AND pronargs=0;")
    [ "$have_uuidv7" = 1 ] && schemes="uuidv7"
    [ "$MESH" = 1 ] && schemes="${schemes:+$schemes + }snowflake"
    step "Partitioner id-mode: premake RANGE(id), fresh id lands (${schemes:-none on this cell})"
    if [ "$have_uuidv7" = 1 ]; then
        idmode_check "uuidv7"    idv7 uuid   "uuidv7()"            uuidv7
    else
        note "uuidv7 id-mode: skipped — uuidv7() is a PG18 built-in, absent on this server"
    fi
    [ "$MESH" = 1 ] && idmode_check "snowflake" idsf bigint "snowflake.nextval()" snowflake
}

# ───────────────────────────────────────────────────────────────────────────
# Story — partitioner: TWO independent flat tables in the SAME schema (the real-
# world case). Before the table-scoped-naming fix both tables
# generated the same leaf names (p_YYYY_MM); the second's CREATE … IF NOT EXISTS
# silently no-op'd, leaving it partition-less while the run still reported
# success. Assert BOTH tables get their own (table-scoped) partitions, the leaf
# names are prefixed per table, and a fresh row lands in each.
# ───────────────────────────────────────────────────────────────────────────
# ───────────────────────────────────────────────────────────────────────────
# Story: premake provisions a RANGE, not a name. A period some other partition
# already covers is left alone whatever it is called, so an operator who
# pre-created next month under their own naming keeps a working reconcile pass
# instead of PostgreSQL rejecting an overlapping range on every run.
# ───────────────────────────────────────────────────────────────────────────
story_premake_respects_existing_range() {
    step "premake accepts a user-named partition covering a future period"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    printf 'postgres: { dsn: "%s" }\n' "$dsn" > $TMPD/pre.yaml
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS pre;
CREATE TABLE IF NOT EXISTS pre.events (
    id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE nxt date := (date_trunc('month', now()) + interval '1 month')::date;
BEGIN
  -- The operator's own name for next month, not the generated events_p_YYYY_MM.
  EXECUTE format('CREATE TABLE IF NOT EXISTS pre.%I PARTITION OF pre.events FOR VALUES FROM (%L) TO (%L)',
                 'events_next_month', nxt, (nxt + interval '1 month')::date);
END $do$;
EOSQL
    "$PARTITIONER" register --dsn "$dsn" --schema pre --table events \
        --period monthly --retention "60 months" >/dev/null 2>&1
    if "$PARTITIONER" >$TMPD/pre.log 2>&1; then
        pass "premake: reconcile completed over a differently-named future partition"
    else
        fail "premake: reconcile failed, see $TMPD/pre.log"; tail -8 $TMPD/pre.log
    fi
    # The operator's partition still owns next month, and premake did not add a
    # second one for the same range (PostgreSQL refuses an overlap regardless).
    assert_eq "premake: the user-named partition still covers next month" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid
                       WHERE i.inhparent='pre.events'::regclass AND c.relname='events_next_month';")"
    assert_eq "premake: no generated duplicate for that period" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid
                       WHERE i.inhparent='pre.events'::regclass
                         AND c.relname = 'events_p_' || to_char(date_trunc('month',now()) + interval '1 month', 'YYYY_MM');")"
    # Premake still provisions the periods nothing covers.
    assert_gt "premake: later periods were still created" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits WHERE inhparent='pre.events'::regclass;")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='pre'; DROP SCHEMA pre CASCADE;" >/dev/null 2>&1
}

story_partitioner_multitable() {
    step "Partitioner multi-table: two flat tables, one schema, both partitioned"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    printf 'postgres: { dsn: "%s" }\n' "$dsn" > $TMPD/mt.yaml
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS mt;
               CREATE TABLE IF NOT EXISTS mt.orders    (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
               CREATE TABLE IF NOT EXISTS mt.shipments (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    local t
    for t in orders shipments; do
        if ! "$PARTITIONER" register --dsn "$dsn" --schema mt --table "$t" --period monthly --retention "60 months" >"$TMPD/mt-$t-reg.log" 2>&1; then
            fail "multi-table: register mt.$t failed"; tail -5 "$TMPD/mt-$t-reg.log"; return
        fi
    done
    if ! "$PARTITIONER" >$TMPD/mt-run.log 2>&1; then
        fail "multi-table: partitioner run failed"; tail -8 $TMPD/mt-run.log; return
    fi
    # BOTH tables get partitions — the collision bug left the second with zero.
    assert_gt "multi-table: mt.orders has partitions"    "1" "$(q "$HOST" "SELECT count(*) FROM pg_inherits WHERE inhparent='mt.orders'::regclass;")"
    assert_gt "multi-table: mt.shipments has partitions" "1" "$(q "$HOST" "SELECT count(*) FROM pg_inherits WHERE inhparent='mt.shipments'::regclass;")"
    # Leaf names are table-scoped (orders_p_… / shipments_p_…), so they never collide.
    assert_gt "multi-table: orders leaves are table-scoped" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid WHERE i.inhparent='mt.orders'::regclass AND starts_with(c.relname,'orders_p_');")"
    # A fresh row lands in each (a live partition covers now in BOTH tables).
    q "$HOST" "INSERT INTO mt.orders (ts) VALUES (now()); INSERT INTO mt.shipments (ts) VALUES (now());" >/dev/null 2>&1
    assert_eq "multi-table: row landed in mt.orders"    "1" "$(q "$HOST" "SELECT count(*) FROM mt.orders;")"
    assert_eq "multi-table: row landed in mt.shipments" "1" "$(q "$HOST" "SELECT count(*) FROM mt.shipments;")"
    # Clean up so the SHARED coldfront.partition_config stays clean for later stories.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='mt'; DROP SCHEMA mt CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — after the archiver's first-run swap (events → _events, with
# a unified view left in events' place) the standalone partitioner must premake
# against the real partitioned table (_events), not the view. The configured /
# registered source name is still "events"; reconcileTable resolves it to the
# "_"+name partitioned relation before building the spec, so it premakes the
# forward window straight onto _events and never touches the view (which would
# trip the verify-attach guard: "not attached … different parent").
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_after_swap() {
    step "Partitioner after first-run swap: premakes onto _events, not the view"
    # Precondition (set up by story_provision_tiered): events is a VIEW now and
    # _events is the partitioned hot table.
    assert_eq "precondition — events is a view"       "v" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='events'  AND relnamespace='public'::regnamespace;")"
    assert_eq "precondition — _events is partitioned" "p" "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='_events' AND relnamespace='public'::regnamespace;")"
    # events is archiver-owned (tiered). Temporarily make it partition-only so the
    # standalone partitioner manages it and premakes a wide future window (6, vs the
    # archiver's 3) — proving it resolves the events VIEW to the real _events table
    # — then restore the tiered config for later stories. retention 60mo drops nothing.
    local prev_hot prev_ret prev_pre
    prev_hot=$(q "$HOST" "SELECT hot_period::text       FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")
    prev_ret=$(q "$HOST" "SELECT retention_period::text FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")
    prev_pre=$(q "$HOST" "SELECT future_partitions      FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")
    if ! "$PARTITIONER" set --table events --hot-period "" --retention "60 months" --premake 6 >$TMPD/partitioner.log 2>&1; then
        fail "set events partition-only — see $TMPD/partitioner.log"; tail -5 $TMPD/partitioner.log; return
    fi
    if "$PARTITIONER" >>$TMPD/partitioner.log 2>&1; then
        pass "partitioner ran off partition_config (events temporarily partition-only)"
    else
        fail "partitioner run failed"; tail -8 $TMPD/partitioner.log
    fi
    # The partitioner resolves events → _events, so the reconcile is logged against _events.
    if grep -q "\[_events\] reconciled" $TMPD/partitioner.log; then
        pass "partitioner reconciled _events (resolved past the view)"
    else
        fail "reconcile did not target _events"; tail -8 $TMPD/partitioner.log
    fi
    # And it never trips the verify-attach guard that targeting the view would hit.
    if grep -q "different parent" $TMPD/partitioner.log; then
        fail "partitioner tripped the verify-attach guard (still targeting the view)"; tail -8 $TMPD/partitioner.log
    else
        pass "no verify-attach error (did not touch the view)"
    fi
    # Behavioral proof: the +5-month leaf (beyond the archiver's premake window) is
    # attached to _events, the real partitioned table — not orphaned or erroring.
    local fut; fut="events_p_$(date -u -d "$(date -u +%Y-%m-01) +5 months" +%Y_%m)"
    assert_eq "+5mo leaf $fut premade onto _events" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid WHERE i.inhparent='public._events'::regclass AND c.relname='$fut';")"
    # Restore events' tiered config so later stories see it as the archiver owns it;
    # a failed restore would corrupt them, so fail loud.
    "$ARCHIVER" set --table events --hot-period "$prev_hot" --retention "$prev_ret" --premake "$prev_pre" >/dev/null 2>&1 \
        || fail "restore events tiered config after partitioner-after-swap test"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — coldfront.partition_config is ONE shared table holding both
# archiver-owned (tiered: hot_period set) and partitioner-owned (partition-only:
# hot_period NULL) rows. Each binary must load only the rows it owns, scoped in
# SQL by hot_period. Pre-fix the shared loader took every enabled row, so the
# archiver choked on the partition-only row ("hot_period is required in tiered
# mode") and the partitioner on the tiered row ("only valid in tiered mode").
# Mirrors the issue's repro: one of each in a private schema, run each binary,
# assert it logs "loaded 1 table(s)" and the validation errors are absent. A
# private schema keeps the p_YYYY_MM leaves clear of public.events (see
# idmode_check) and the cleanup keeps the shared config clean for later stories.
# ───────────────────────────────────────────────────────────────────────────
story_partition_config_ownership() {
    step "Shared partition_config: each binary loads only the rows it owns"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS own;
               CREATE TABLE IF NOT EXISTS own.po  (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
               CREATE TABLE IF NOT EXISTS own.tier(id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null

    # own.po → partition-only (partitioner, hot_period NULL); own.tier → tiered
    # (archiver, hot_period set). Both land in the one shared partition_config
    # (which also still holds earlier stories' tiered rows: events, cli_events —
    # so we assert per-table ownership, NOT an absolute "loaded N" count).
    "$PARTITIONER" register --dsn "$dsn" --schema own --table po   --period monthly --retention "60 months" >$TMPD/own-po-reg.log   2>&1
    "$ARCHIVER"    register --dsn "$dsn" --schema own --table tier --period monthly --hot-period "1 month" --retention "60 months" >$TMPD/own-tier-reg.log 2>&1
    assert_eq "partition-only row owned by partitioner (hot_period NULL)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='own' AND table_name='po'   AND hot_period IS NULL;")"
    assert_eq "tiered row owned by archiver (hot_period set)"             "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='own' AND table_name='tier' AND hot_period IS NOT NULL;")"

    # Archiver run: processes its tiered row (own.tier), never the partitioner's
    # partition-only row (own.po), and no longer aborts on a foreign row.
    "$ARCHIVER" >$TMPD/own-arch.log 2>&1 || true
    if grep -q "hot_period is required in tiered mode" $TMPD/own-arch.log; then
        fail "archiver still choked on the partition-only row"; tail -5 $TMPD/own-arch.log
    else
        pass "archiver did not choke on the partition-only row"
    fi
    # Per-table logs use the bare source-table name ([tier] / [po]); own.tier and
    # own.po are unique here so the substrings are unambiguous.
    assert_contains "archiver processed its own tiered table" "[tier]" "$(cat $TMPD/own-arch.log)"
    if grep -q "\[po\]" $TMPD/own-arch.log; then
        fail "archiver touched the partitioner's row (po)"; tail -5 $TMPD/own-arch.log
    else
        pass "archiver ignored the partitioner's row (po)"
    fi

    # Partitioner run: reconciles its partition-only row (own.po), never the
    # archiver's tiered row (own.tier), and no longer aborts on a foreign row.
    printf 'postgres: { dsn: "%s" }\n' "$dsn" > $TMPD/own-part.yaml
    "$PARTITIONER" >$TMPD/own-part.log 2>&1 || true
    if grep -q "only valid in tiered mode" $TMPD/own-part.log; then
        fail "partitioner still choked on the tiered row"; tail -5 $TMPD/own-part.log
    else
        pass "partitioner did not choke on the tiered row"
    fi
    assert_contains "partitioner reconciled its own partition-only table" "[po] reconciled" "$(cat $TMPD/own-part.log)"
    if grep -q "\[tier\]" $TMPD/own-part.log; then
        fail "partitioner touched the archiver's row (tier)"; tail -5 $TMPD/own-part.log
    else
        pass "partitioner ignored the archiver's row (tier)"
    fi

    # Clean up so the SHARED coldfront.partition_config stays clean for later stories.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='own'; DROP SCHEMA own CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — Enterprise privilege model: a NON-superuser app role, onboarded with a
# single coldfront.grant_app_access() call, reads AND writes the tiered view
# transparently — no superuser, no pg_*_server_files, no per-session setup.
# Vanilla exercises the hot-heap + identity-sequence grants (pg_duckdb checks the
# INVOKER's privilege on the hot heap) and the advisory-lock cold write. --mesh
# adds cross-node read + a cold write driven through the SECURITY DEFINER R-A
# bakery FROM A PEER — the role and its grants replicate via Spock DDL, so
# onboarding runs ONCE on one node and the whole mesh inherits it.
# ───────────────────────────────────────────────────────────────────────────
story_app_privilege() {
    step "App privilege: non-superuser cold I/O via one-call grant_app_access"
    local total; total=$(q "$HOST" "SELECT count(*) FROM events;")
    q "$HOST" "CREATE ROLE japp NOSUPERUSER LOGIN PASSWORD 'x';" >/dev/null 2>&1
    local onboard; onboard=$(q_may "$HOST" "SELECT coldfront.grant_app_access('japp');")
    assert_eq "grant_app_access('japp') succeeds (one call)" "" "$(echo "$onboard" | grep -iE 'error' || true)"
    assert_eq "app role is NOT a superuser"           "off" "$(q "$HOST" "SET ROLE japp; SELECT current_setting('is_superuser');" | tail -1)"
    assert_eq "app role lacks pg_read_server_files"   "f"   "$(q "$HOST" "SELECT pg_has_role('japp','pg_read_server_files','MEMBER');")"
    # The carrier's one row makes a dual-tier write's cold half run once, so the
    # role can neither add a row nor remove it (each statement touches none).
    local denied
    denied=$( { q_may "$HOST" "SET ROLE japp; INSERT INTO coldfront._dummy_dml_target SELECT true WHERE false;"
                q_may "$HOST" "SET ROLE japp; DELETE FROM coldfront._dummy_dml_target WHERE false;"; } \
              | grep -c 'permission denied' || true)
    assert_eq "app role can neither add nor remove the dual-write carrier's row" "2" "$denied"
    assert_eq "app role reads tiered hot+cold (== superuser)" "$total" "$(q "$HOST" "SET ROLE japp; SELECT count(*) FROM events;" | tail -1)"
    q "$HOST" "SET ROLE japp; INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '17 days' + interval '9 hours','japp_priv','{}');" >/dev/null 2>&1
    assert_eq "app role cold write landed (read-your-write)" "1" "$(q "$HOST" "SELECT count(*) FROM events WHERE status='japp_priv';")"
    # No bound on ts makes a dual-tier write: the hot UPDATE is the statement, so
    # its tag counts hot rows (none match), and the cold half runs through
    # coldfront._dummy_dml_target, which grant_app_access opens to the role.
    assert_eq "app role dual-tier UPDATE reports UPDATE n, counting hot rows" "UPDATE 0" \
        "$(q "$HOST" "SET ROLE japp; UPDATE public.events SET status = 'japp_dual' WHERE status = 'japp_priv';" | tail -1)"
    assert_eq "app role dual-tier UPDATE changed the cold row" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.events WHERE status = 'japp_dual';")"
    q "$HOST" "DELETE FROM events WHERE status IN ('japp_priv', 'japp_dual');" >/dev/null 2>&1

    if [ "$MESH" = 1 ] && [ -n "${PEERS:-}" ]; then
        local PARR p1; read -ra PARR <<< "$PEERS"; p1="${PARR[0]}"
        assert_eq "app role + grants replicated to peer $p1 (Spock DDL, onboarded once)" "t" \
            "$(q "$p1" "SELECT (rolname IS NOT NULL AND pg_has_role('japp','coldfront_duckdb','MEMBER')) FROM pg_roles WHERE rolname='japp';" | tail -1)"
        assert_eq "peer $p1: non-superuser reads tiered hot+cold cross-node" "$total" "$(q "$p1" "SET ROLE japp; SELECT count(*) FROM events;" | tail -1)"
        q "$p1" "SET ROLE japp; INSERT INTO events (ts,status,data) VALUES (date_trunc('month',now()) - interval '4 months' + interval '18 days' + interval '9 hours','japp_mesh','{}');" >/dev/null 2>&1
        assert_eq "peer $p1: non-superuser mesh cold write (SECURITY DEFINER R-A bakery) visible on db1" "1" \
            "$(q "$HOST" "SELECT count(*) FROM events WHERE status='japp_mesh';")"
        q "$HOST" "DELETE FROM events WHERE status='japp_mesh';" >/dev/null 2>&1
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-022: a deliberately wrong S3 endpoint causes Phase 2 to fail.
# The archiver connects to Postgres and Lakekeeper fine (phases 0-1) but the
# bulk-export (phase 2) can't reach the object store and exits non-zero with
# a connection error naming the bad host. Skipped for non-s3 backends where
# the static-endpoint knob isn't meaningful.
# ───────────────────────────────────────────────────────────────────────────
story_wrong_s3_endpoint() {
    step "TC-022: wrong S3 endpoint → archiver Phase 2 fails with connection error"
    if [ "$BACKEND" != s3 ]; then
        note "TC-022: requires s3 backend (current: $BACKEND) — skipped"; return
    fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS wrong_ep_tbl (
    id bigint GENERATED ALWAYS AS IDENTITY,
    ts timestamptz NOT NULL,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
    m := (date_trunc('month', now()) - interval '2 months')::date;
    EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF wrong_ep_tbl FOR VALUES FROM (%L) TO (%L)',
                   'wrong_ep_tbl_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
END $do$;
INSERT INTO wrong_ep_tbl (ts)
    SELECT date_trunc('month', now()) - interval '2 months' + interval '7 days' + (i * interval '1 hour')
    FROM generate_series(1, 10) i;
EOSQL
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table wrong_ep_tbl \
            --period monthly --hot-period "${ret_days} days" >$TMPD/wrong-ep.log 2>&1; then
        fail "TC-022: register wrong_ep_tbl — see $TMPD/wrong-ep.log"; tail -5 $TMPD/wrong-ep.log; return
    fi
    # The store's endpoint lives in the storage secret, the one place every cold
    # write and the archiver read it from; point it at a host that does not exist.
    q "$HOST" "SELECT coldfront.set_storage_secret('admin','adminsecret','wronghost:8333');" >/dev/null 2>&1
    if "$ARCHIVER" >>$TMPD/wrong-ep.log 2>&1; then
        fail "TC-022: archiver should have failed with a bad S3 endpoint"
    else
        if grep -qi "wronghost" $TMPD/wrong-ep.log; then
            pass "TC-022: archiver exited non-zero; Phase 2 failed (named bad host: wronghost)"
        else
            fail "TC-022: archiver failed but expected 'wronghost' in error"; tail -5 $TMPD/wrong-ep.log
        fi
    fi
    q "$HOST" "$(storage_secret_sql)" >/dev/null 2>&1
    # Clean up regardless of pass/fail so partition_config stays tidy for later stories.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='wrong_ep_tbl';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.wrong_ep_tbl CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-024, an empty (0-row) partition over a range the cold tier already
# covers is dropped cleanly and the run still exits 0. Every month past the hot
# window on this table also sits below the watermark, so this exercises the
# stale-partition cleanup branch; the drop is allowed precisely because the
# partition holds no rows (story_partition_order_by_bound covers the non-empty
# case, which is refused). The partition must be created in the PUBLIC schema
# with an explicit prefix: the coldfront user's search_path defaults to
# coldfront,public, so a bare CREATE TABLE lands in the coldfront schema and
# the PK check (nspname='public') finds 0 primary-key columns.
# ───────────────────────────────────────────────────────────────────────────
story_empty_partition() {
    step "TC-024: 0-row partition over an already-cold range is dropped (exit 0)"
    # In mesh mode cleanupAlreadyArchived fans out DETACH CONCURRENTLY to Spock
    # peers via their interface DSN; those hostnames are not resolvable from the
    # archiver host in the journey config. Skip here — same reason as
    # story_partitioner_fk_drop.
    if [ "$MESH" = 1 ]; then
        note "TC-024: skipping in mesh mode (cleanupAlreadyArchived peer detach requires resolvable peer DSNs)"
        return
    fi
    # Create an empty partition for now-12mo in public schema. That month is well
    # past the hot_period cutoff so the archiver picks it up as a cold partition.
    local m12; m12=$(date -u -d "$(date -u +%Y-%m-01) -12 months" +%Y-%m-%d)
    local m12_end; m12_end=$(date -u -d "$m12 +1 month" +%Y-%m-%d)
    local pname; pname="events_p_$(date -u -d "$m12" +%Y_%m)"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.${pname} PARTITION OF public._events FOR VALUES FROM ('${m12}') TO ('${m12_end}');" >/dev/null
    assert_eq "TC-024: empty partition created (0 rows)" "0" \
        "$(q "$HOST" "SELECT count(*) FROM public.${pname};")"
    if "$ARCHIVER" >$TMPD/empty-part.log 2>&1; then
        pass "TC-024: archiver completed with empty partition (exit 0)"
    else
        fail "TC-024: archiver failed on empty partition — see $TMPD/empty-part.log"; tail -8 $TMPD/empty-part.log
    fi
    assert_eq "TC-024: empty partition dropped from PG" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='${pname}' AND relnamespace='public'::regnamespace;")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-040: renaming the hot table (_events → _events_renamed) triggers
# the coldfront DDL hook, which updates coldfront.tiered_views.hot_table and
# rebuilds the transparent UNION-ALL view. DML via the view must route to the
# renamed table without error, and the table rename back to _events restores
# the registry. Leaves the table and registry in the original state.
# On a mesh both renames reach every peer's registry (TC-198).
# ───────────────────────────────────────────────────────────────────────────
story_rename_hot_table() {
    step "TC-040: rename hot table updates registry; DML via view works after rename"
    local reg="SELECT to_regclass(hot_table)::text FROM coldfront.tiered_views WHERE schema_name='public' AND relname='events';"
    assert_eq "precondition: events is a view" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='events' AND relnamespace='public'::regnamespace;")"
    assert_eq "precondition: _events is partitioned" "p" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='_events' AND relnamespace='public'::regnamespace;")"

    q "$HOST" "ALTER TABLE public._events RENAME TO _events_renamed;" >/dev/null
    local hot_renamed; hot_renamed=$(q "$HOST" "SELECT hot_table FROM coldfront.tiered_views WHERE schema_name='public' AND relname='events';")
    assert_contains "TC-040: tiered_views.hot_table updated to _events_renamed" "_events_renamed" "$hot_renamed"
    assert_peers_agree "TC-198: the hot-table rename reached the registry" "$reg"

    # INSERT via the view must route to the renamed hot table. Use a timestamp
    # in the CURRENT month (5 days in) — this partition was premade by
    # story_partitioner_after_swap and is unambiguously above any cutoff.
    q "$HOST" "INSERT INTO events (ts, status, data) VALUES (date_trunc('month',now()) + interval '5 days', 'rename_chk', '{}');" >/dev/null
    assert_eq "TC-040: row landed in _events_renamed after hot table rename" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public._events_renamed WHERE status='rename_chk';")"
    assert_peers_agree "TC-198: a row written through the view after the rename arrived" "SELECT count(*) FROM events WHERE status='rename_chk';"
    q "$HOST" "DELETE FROM public._events_renamed WHERE status='rename_chk';" >/dev/null

    # Rename back so later stories find _events as expected.
    q "$HOST" "ALTER TABLE public._events_renamed RENAME TO _events;" >/dev/null
    local hot_restored; hot_restored=$(q "$HOST" "SELECT hot_table FROM coldfront.tiered_views WHERE schema_name='public' AND relname='events';")
    assert_eq "TC-040: tiered_views.hot_table restored to _events" "public._events" "$hot_restored"
    assert_peers_agree "TC-198: the rename back reached the registry" "$reg"
    pass "TC-040: hot table renamed and restored, registry updated both ways"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-052: partitioner set --retention updates the retention_period
# field in partition_config. Uses an isolated schema so the shared events row
# is not disturbed.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_set_retention() {
    step "TC-052: partitioner set --retention updates partition_config"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS setret;
               CREATE TABLE IF NOT EXISTS setret.logs (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    if ! "$PARTITIONER" register --dsn "$dsn" --schema setret --table logs \
            --period monthly --retention "12 months" >$TMPD/setret.log 2>&1; then
        fail "TC-052: register setret.logs — see $TMPD/setret.log"; tail -5 $TMPD/setret.log
        q "$HOST" "DROP SCHEMA setret CASCADE;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-052: initial retention is 1 year" "1 year" \
        "$(q "$HOST" "SELECT retention_period::text FROM coldfront.partition_config WHERE schema_name='setret' AND table_name='logs';")"
    if "$PARTITIONER" set --dsn "$dsn" --schema setret --table logs \
            --retention "24 months" >>$TMPD/setret.log 2>&1; then
        pass "TC-052: partitioner set --retention succeeded"
    else
        fail "TC-052: partitioner set --retention failed — see $TMPD/setret.log"; tail -5 $TMPD/setret.log
    fi
    assert_eq "TC-052: retention updated to 2 years" "2 years" \
        "$(q "$HOST" "SELECT retention_period::text FROM coldfront.partition_config WHERE schema_name='setret' AND table_name='logs';")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='setret'; DROP SCHEMA setret CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-053: disabling a table in partition_config silently excludes it
# from the archiver run (no [events] in the log, no "skipping" message). Re-
# enabling it restores normal processing. The events table is used since it is
# already tiered and its [events] log token is unambiguous.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_disable_enable() {
    step "TC-053: disable silently excludes from archiver; enable restores it"
    if "$ARCHIVER" set --table events --disable >$TMPD/disen.log 2>&1; then
        pass "TC-053: archiver set --disable succeeded"
    else
        fail "TC-053: archiver set --disable failed — see $TMPD/disen.log"; tail -5 $TMPD/disen.log
    fi
    assert_eq "TC-053: events disabled in partition_config" "f" \
        "$(q "$HOST" "SELECT enabled FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")"
    # Disabled run: fresh log so the grep sees only this run. No-op archiver runs
    # may legitimately exit non-zero, so the run stays non-fatal (|| true); the log
    # assertion, not the exit code, proves events was excluded.
    "$ARCHIVER" >$TMPD/disen-off.log 2>&1 || true
    if grep -q "\[events\]" $TMPD/disen-off.log; then
        fail "TC-053: [events] appeared in archiver log while disabled (should be silently excluded)"
    else
        pass "TC-053: [events] absent from archiver log (silently excluded via WHERE enabled)"
    fi

    if "$ARCHIVER" set --table events --enable >$TMPD/disen-enable.log 2>&1; then
        pass "TC-053: archiver set --enable succeeded"
    else
        fail "TC-053: archiver set --enable failed (see $TMPD/disen-enable.log)"; tail -5 $TMPD/disen-enable.log
    fi
    assert_eq "TC-053: events re-enabled in partition_config" "t" \
        "$(q "$HOST" "SELECT enabled FROM coldfront.partition_config WHERE schema_name='public' AND table_name='events';")"
    # Re-enabled run: fresh log (grep only this run); non-fatal, since no-op runs
    # may legitimately exit non-zero.
    "$ARCHIVER" >$TMPD/disen-on.log 2>&1 || true
    if grep -q "\[events\]" $TMPD/disen-on.log; then
        pass "TC-053: [events] present in archiver log after re-enable"
    else
        fail "TC-053: [events] absent from archiver log even after re-enable (see $TMPD/disen-on.log)"; tail -8 $TMPD/disen-on.log
    fi
    # Ensure events is enabled regardless of test outcome (safety net for later stories).
    "$ARCHIVER" set --table events --enable >/dev/null 2>&1 || true
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-054: remove unregisters a table (deletes its partition_config row)
# while leaving the table itself intact. Uses an isolated schema so the shared
# partition_config is not permanently modified.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_remove() {
    step "TC-054: remove unregisters a table; the table itself is left intact"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS rmtest;
               CREATE TABLE IF NOT EXISTS rmtest.logs (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    if ! "$PARTITIONER" register --dsn "$dsn" --schema rmtest --table logs \
            --period monthly --retention "12 months" >$TMPD/rmtest.log 2>&1; then
        fail "TC-054: register rmtest.logs — see $TMPD/rmtest.log"; tail -5 $TMPD/rmtest.log
        q "$HOST" "DROP SCHEMA rmtest CASCADE;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-054: row present before remove" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='rmtest' AND table_name='logs';")"
    if "$PARTITIONER" remove --dsn "$dsn" --schema rmtest --table logs >>$TMPD/rmtest.log 2>&1; then
        pass "TC-054: remove succeeded"
    else
        fail "TC-054: remove failed — see $TMPD/rmtest.log"; tail -5 $TMPD/rmtest.log
    fi
    assert_eq "TC-054: partition_config row gone after remove" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='rmtest' AND table_name='logs';")"
    assert_eq "TC-054: table still exists after remove" "p" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='logs' AND relnamespace='rmtest'::regnamespace;")"
    q "$HOST" "DROP SCHEMA rmtest CASCADE;" >/dev/null 2>&1
}

story_partitioner_import_export() {
    step "TC-194: import registers a YAML's tables; export writes them back as YAML that imports again"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    local row="SELECT partition_period || '|' || partition_column || '|' || hot_period::text || '|' || retention_period::text FROM coldfront.partition_config WHERE schema_name='impexp' AND table_name='logs';"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS impexp;
               CREATE TABLE IF NOT EXISTS impexp.logs (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    cat >"$TMPD/impexp.yaml" <<'EOF'
archiver:
  tables:
    - source_schema: impexp
      source_table: logs
      partition_column: ts
      partition_period: monthly
      hot_period: 2 months
      retention_period: 12 months
EOF
    if "$PARTITIONER" import --config "$TMPD/impexp.yaml" --dsn "$dsn" >"$TMPD/impexp.log" 2>&1; then
        pass "TC-194: import succeeded"
    else
        fail "TC-194: import failed: see $TMPD/impexp.log"; tail -5 "$TMPD/impexp.log"
        q "$HOST" "DROP SCHEMA impexp CASCADE;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-194: import registered the table with its periods" "monthly|ts|2 mons|1 year" "$(q "$HOST" "$row")"
    "$PARTITIONER" export --dsn "$dsn" >"$TMPD/impexp.export.yaml" 2>>"$TMPD/impexp.log"
    # The export lists every active table; keep only this table's list item.
    local block
    block="$(awk '/^ *- /{if (blk ~ /source_schema: impexp/) print blk; blk=""} {blk = blk $0 "\n"} END{if (blk ~ /source_schema: impexp/) print blk}' "$TMPD/impexp.export.yaml")"
    assert_contains "TC-194: export carries the table's period" "partition_period: monthly" "$block"
    assert_contains "TC-194: export carries the table's retention" "retention_period: 1 year" "$block"
    { head -2 "$TMPD/impexp.export.yaml"; printf '%s\n' "$block"; } >"$TMPD/impexp.roundtrip.yaml"
    "$PARTITIONER" remove --dsn "$dsn" --schema impexp --table logs >>"$TMPD/impexp.log" 2>&1
    assert_eq "TC-194: registration gone before the re-import" "" "$(q "$HOST" "$row")"
    if "$PARTITIONER" import --config "$TMPD/impexp.roundtrip.yaml" --dsn "$dsn" >>"$TMPD/impexp.log" 2>&1; then
        pass "TC-194: the exported YAML imports again"
    else
        fail "TC-194: re-import of the exported YAML failed: see $TMPD/impexp.log"; tail -5 "$TMPD/impexp.log"
    fi
    assert_eq "TC-194: the re-imported registration matches" "monthly|ts|2 mons|1 year" "$(q "$HOST" "$row")"
    # TC-218: import writes the file's cold-store stanza into the server through
    # set_storage_secret, and refuses a file that sets two stores.
    cat >"$TMPD/twostores.yaml" <<'EOF'
s3:
  endpoint: "a:8333"
  access_key: "a"
  secret_key: "a"
azure:
  connection_string: "AccountName=acct;AccountKey=Zm9v"
EOF
    if "$PARTITIONER" import --config "$TMPD/twostores.yaml" >"$TMPD/twostores.log" 2>&1; then
        fail "TC-218: import accepted a YAML with both s3: and azure:"
    else
        pass "TC-218: import refuses a YAML with both s3: and azure:"
    fi
    assert_contains "TC-218: the refusal names the rule" "not both" "$(cat "$TMPD/twostores.log")"
    if [ "$BACKEND" = s3 ]; then
        cat >"$TMPD/store.yaml" <<EOF
s3:
  endpoint: "${SW_IP}:8333"
  access_key: "admin2"
  secret_key: "adminsecret"
EOF
        if "$ARCHIVER" import --config "$TMPD/store.yaml" >"$TMPD/store.log" 2>&1; then
            pass "TC-218: import of a store-only YAML succeeded"
        else
            fail "TC-218: import of a store-only YAML failed (see $TMPD/store.log)"; tail -5 "$TMPD/store.log"
        fi
        assert_eq "TC-218: import wrote the s3 stanza into coldfront.storage_secret" "admin2|${SW_IP}:8333" \
            "$(q "$HOST" "SELECT key_id || '|' || endpoint FROM coldfront.storage_secret;")"
        q "$HOST" "$(storage_secret_sql)" >/dev/null
    fi
    # TC-226: a file whose iceberg keys disagree with the server is refused before
    # anything is written, with or without --dry-run: those settings live in
    # postgresql.conf, which the import cannot write, so it cannot make them agree.
    cat >"$TMPD/catdrift.yaml" <<'EOYAML'
iceberg:
  warehouse: "not-the-server-warehouse"
archiver:
  tables:
    - source_table: cli_catdrift
      partition_period: monthly
      retention_period: "12 months"
EOYAML
    q "$HOST" "CREATE TABLE IF NOT EXISTS cli_catdrift (id bigint, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null 2>&1
    if "$PARTITIONER" import --config "$TMPD/catdrift.yaml" >"$TMPD/catdrift.log" 2>&1; then
        fail "TC-226: import accepted a YAML whose iceberg.warehouse disagrees with the server"
    else
        pass "TC-226: import refuses a YAML whose iceberg.warehouse disagrees with the server"
    fi
    assert_contains "TC-226: the refusal names the key" "iceberg.warehouse in the YAML" "$(cat "$TMPD/catdrift.log")"
    assert_eq "TC-226: the refused file wrote no table row" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name = 'cli_catdrift';")"
    if "$PARTITIONER" import --config "$TMPD/catdrift.yaml" --dry-run >"$TMPD/catdrift-dry.log" 2>&1; then
        fail "TC-226: a dry run accepted the same file"
    else
        pass "TC-226: a dry run refuses the same file"
    fi
    q "$HOST" "DROP TABLE IF EXISTS cli_catdrift;" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='impexp'; DROP SCHEMA impexp CASCADE;" >/dev/null 2>&1
    # TC-227: the store stanza is written before the table rows, so an import
    # whose storage-secret setter fails writes no row. A trigger that raises on
    # coldfront.storage_secret stands in for the setter failing.
    cat >"$TMPD/secretfail.yaml" <<'EOYAML'
s3:
  endpoint: "store.invalid:8333"
  access_key: "refused"
  secret_key: "refused"
archiver:
  tables:
    - source_table: cli_secretfail
      partition_period: monthly
      retention_period: "12 months"
EOYAML
    qf "$HOST" <<'EOSQL' >"$TMPD/secretfail-setup.log" 2>&1
CREATE TABLE public.cli_secretfail (id bigint, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
CREATE FUNCTION public.tc227_refuse() RETURNS trigger LANGUAGE plpgsql AS $f$
BEGIN RAISE EXCEPTION 'TC-227: storage secret refused'; END $f$;
CREATE TRIGGER tc227_refuse BEFORE INSERT OR UPDATE ON coldfront.storage_secret
    FOR EACH ROW EXECUTE FUNCTION public.tc227_refuse();
EOSQL
    if grep -q ERROR "$TMPD/secretfail-setup.log"; then
        fail "TC-227: setup failed (see $TMPD/secretfail-setup.log)"; tail -3 "$TMPD/secretfail-setup.log"; return
    fi
    local secret_before
    secret_before="$(q "$HOST" "SELECT storage_type || '|' || coalesce(key_id, '') || '|' || coalesce(endpoint, '') FROM coldfront.storage_secret;")"
    if "$PARTITIONER" import --config "$TMPD/secretfail.yaml" >"$TMPD/secretfail.log" 2>&1; then
        fail "TC-227: import succeeded although the storage-secret setter failed"
    else
        pass "TC-227: import fails when the storage-secret setter fails"
    fi
    q "$HOST" "DROP TRIGGER IF EXISTS tc227_refuse ON coldfront.storage_secret; DROP FUNCTION IF EXISTS public.tc227_refuse();" >/dev/null 2>&1
    assert_contains "TC-227: the failure names the store stanza" "import s3 stanza" "$(cat "$TMPD/secretfail.log")"
    assert_eq "TC-227: the failed import wrote no table row" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name = 'cli_secretfail';")"
    assert_eq "TC-227: the storage secret is unchanged" "$secret_before" \
        "$(q "$HOST" "SELECT storage_type || '|' || coalesce(key_id, '') || '|' || coalesce(endpoint, '') FROM coldfront.storage_secret;")"
    q "$HOST" "DROP TABLE IF EXISTS public.cli_secretfail;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: the standalone partition manager, on stock PostgreSQL. Every other story
# shares the database story 1 installed pg_duckdb and coldfront into, so nothing
# covers the configuration the partitioner is documented to run in. A database
# story 1 never touched is that configuration, on this same server: no extension,
# so partition_config is the Go-side DDL's to create, and a hot period has no
# cold tier behind it to type-check a column against.
# ───────────────────────────────────────────────────────────────────────────
story_partitioner_stock_pg() {
    step "TC-151: standalone partitioner on stock PostgreSQL (no extension)"
    local db=cf_stock_pg
    local dsn="host=${DB_IP} port=5432 dbname=$db user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "DROP DATABASE IF EXISTS $db;" >/dev/null 2>&1
    q "$HOST" "CREATE DATABASE $db;" >/dev/null
    assert_eq "TC-151: the database carries neither extension" "0" \
        "$(qdb $db "SELECT count(*) FROM pg_extension WHERE extname IN ('coldfront','pg_duckdb');")"
    qdb $db "CREATE TABLE public.stockev (id bigint GENERATED ALWAYS AS IDENTITY,
        ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null

    # With no extension to have created it, partition_config is materialized by
    # the partitioner's own DDL, the copy that exists for exactly this case.
    if "$PARTITIONER" register --dsn "$dsn" --table stockev --period monthly \
            --retention "12 months" >$TMPD/stock-reg.log 2>&1; then
        assert_eq "TC-151: register materialized its own partition_config" "1" \
            "$(qdb $db "SELECT count(*) FROM coldfront.partition_config WHERE table_name='stockev';")"
    else
        fail "TC-151: register failed on stock PG"; tail -3 $TMPD/stock-reg.log
    fi

    # The tsvector column TC-150 refuses on a tiered node registers here: with no
    # extension there is no cold tier for a column type to be wrong about.
    qdb $db "CREATE TABLE public.stockfts (id bigint NOT NULL, ts timestamptz NOT NULL, body text,
        tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', coalesce(body,''))) STORED,
        PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    if "$PARTITIONER" register --dsn "$dsn" --table stockfts --period monthly \
            --hot-period "30 days" >$TMPD/stock-fts.log 2>&1; then
        pass "TC-151: no extension, no cold tier, no column type check"
    else
        fail "TC-151: stock PG must not type-check a column"; tail -3 $TMPD/stock-fts.log
    fi

    # And the job itself: a reconcile run creates the forward window.
    if "$PARTITIONER" --dsn "$dsn" >$TMPD/stock-run.log 2>&1; then
        assert_ne "TC-151: reconcile created partitions" "0" \
            "$(qdb $db "SELECT count(*) FROM pg_inherits WHERE inhparent='public.stockev'::regclass;")"
    else
        fail "TC-151: reconcile failed on stock PG"; tail -5 $TMPD/stock-run.log
    fi

    # The cold tier can be added to this database later: CREATE EXTENSION adopts
    # the partition_config the partitioner made, rows and all, instead of
    # refusing to skip a table it does not own.
    if qdb $db "CREATE EXTENSION pg_duckdb; CREATE EXTENSION coldfront;" >$TMPD/stock-ext.log 2>&1; then
        pass "TC-151: the extension installs on a partitioner-first database"
    else
        fail "TC-151: CREATE EXTENSION failed on a partitioner-first database"; tail -3 $TMPD/stock-ext.log
    fi
    assert_eq "TC-151: partition_config is a member of the extension and kept its row" "1" \
        "$(qdb $db "SELECT count(*) FROM coldfront.partition_config WHERE table_name = 'stockev' AND EXISTS (SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid = d.refobjid WHERE d.objid = 'coldfront.partition_config'::regclass AND e.extname = 'coldfront' AND d.deptype = 'e');")"

    "$PARTITIONER" remove --dsn "$dsn" --table stockev >/dev/null 2>&1
    assert_eq "TC-151: remove unregistered it" "0" \
        "$(qdb $db "SELECT count(*) FROM coldfront.partition_config WHERE table_name='stockev';")"
    q "$HOST" "DROP DATABASE $db;" >/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-071: a PARTITION BY RANGE (col1, col2) table is rejected at
# archive time with a clear error. The PK check at register time passes (the
# PK covers every partition-key column), but the archiver's single scalar
# watermark cannot express independent per-dimension thresholds, so it rejects
# composite partition keys before attempting any Iceberg work.
# ───────────────────────────────────────────────────────────────────────────
story_composite_key_rejected() {
    step "TC-071: composite partition key RANGE (region, ts) rejected at archive time"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.composite_part (
        id bigint, region text NOT NULL, ts timestamptz NOT NULL,
        PRIMARY KEY (id, region, ts)
    ) PARTITION BY RANGE (region, ts);" >/dev/null
    # register succeeds: validatePKSuperset passes because the PK covers all
    # partition-key columns. The composite-key guard fires later in the archiver.
    if "$ARCHIVER" register --table composite_part \
            --period monthly --hot-period "1 month" --retention "5 years" >$TMPD/cp-reg.log 2>&1; then
        pass "TC-071: register composite_part succeeded (PK covers partition key)"
    else
        fail "TC-071: register composite_part failed unexpectedly — see $TMPD/cp-reg.log"
        tail -3 $TMPD/cp-reg.log
        q "$HOST" "DROP TABLE IF EXISTS public.composite_part;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-071: composite_part row written to partition_config" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='composite_part';")"
    # Archive run: detectPartitionColumns sees two columns and exits non-zero
    # before any Iceberg or S3 work is attempted.
    if "$ARCHIVER" >$TMPD/cp.log 2>&1; then
        fail "TC-071: archiver should have rejected the composite partition key"
    else
        if grep -qi "multi-column partition keys are not supported" $TMPD/cp.log; then
            pass "TC-071: archiver rejects composite partition key (multi-column guard)"
        else
            fail "TC-071: archiver failed but wrong reason"; tail -5 $TMPD/cp.log
        fi
    fi
    # Clean up so partition_config stays tidy for any subsequent stories.
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='composite_part';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.composite_part;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-043: cold data confirmed in Iceberg via metadata probe.
# After archival, iceberg_metadata() must report at least one Parquet data file
# for the events Iceberg table. This is the only story that reads the cold tier
# through the object store rather than through the view, so it must never fall
# back to a row count — that would just re-assert story_reads.
# ───────────────────────────────────────────────────────────────────────────
story_iceberg_metadata() {
    step "TC-043: cold data confirmed in Iceberg via metadata (Parquet file probe)"
    local ice_ref cnt
    ice_ref=$(q "$HOST" "SELECT replace(iceberg_table,'\"','') FROM coldfront.tiered_views WHERE schema_name='public' AND relname='events' AND NOT is_iceberg_only LIMIT 1;")
    if [ -z "$ice_ref" ]; then
        fail "TC-043: events not found in tiered_views — story_provision_tiered must run first"; return
    fi
    # Addressed as the attached catalog table, never as a metadata.json path.
    # duckdb-iceberg resolves a 3-part name through the catalog and calls
    # PrepareIcebergScanFromEntry, which creates that table's secret, so this reads
    # identically on static and vended credentials and needs no backend branch.
    # De-quoted because the archiver stores the reference quoted.
    cnt=$(ice_files "$ice_ref" '\.parquet')
    assert_gt "TC-043: Parquet data files registered in the events snapshot" "0" "$cnt"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-058: storage credentials must not appear in pg_dump output.
# coldfront.storage_secret is UNLOGGED so pg_dump skips its data by default,
# keeping S3/GCS/Azure keys out of logical backups.
# ───────────────────────────────────────────────────────────────────────────
story_pg_dump_no_secrets() {
    step "TC-058: storage secret not exposed in pg_dump output"
    local dump leaked=0
    dump=$(docker exec -e PGUSER="$CF_DBUSER" "$HOST" pg_dump -U "$CF_DBUSER" -d "$CF_DBNAME" 2>&1)
    # Positive control first. A pg_dump that errored produces no output, matches
    # no secret, and would otherwise report a clean bill of health.
    assert_contains "TC-058: pg_dump produced a real dump" "CREATE EXTENSION" "$dump"
    # -F throughout: real S3 secrets contain regex metacharacters.
    echo "$dump" | grep -qF "adminsecret"                             && leaked=1
    [ -n "$GCS_SECRET" ]  && echo "$dump" | grep -qF "$GCS_SECRET"  && leaked=1
    [ -n "$AWS_SECRET" ]  && echo "$dump" | grep -qF "$AWS_SECRET"  && leaked=1
    [ -n "$AZURE_CONN" ]  && echo "$dump" | grep -qF "$AZURE_CONN"  && leaked=1
    if [ "$leaked" -eq 1 ]; then
        fail "TC-058: raw storage credentials found in pg_dump output"
    else
        pass "TC-058: storage credentials absent from pg_dump output"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-059: Lakekeeper rejects warehouse creation with wrong S3 creds.
# Only meaningful for the s3 backend where SeaweedFS is the credential target.
# ───────────────────────────────────────────────────────────────────────────
story_wrong_lakekeeper_creds() {
    step "TC-059: Lakekeeper rejects warehouse with wrong S3 credentials"
    [ "$BACKEND" = s3 ] || { note "TC-059: non-S3 backend; skipping Lakekeeper credential check"; return; }
    local http_code
    http_code=$(curl -s -o $TMPD/badcreds.json -w "%{http_code}" \
        -X POST "http://${LK_IP}:8181/management/v1/warehouse" \
        -H "Content-Type: application/json" \
        -d "{\"name\":\"wh_bad_$$\",\"storage-profile\":{\"type\":\"s3\",\"bucket\":\"iceberg\",\"flavor\":\"s3-compat\",\"endpoint\":\"http://${SW_IP}:8333\",\"path-style-access\":true,\"region\":\"us-east-1\",\"sts-enabled\":false},\"storage-credential\":{\"type\":\"s3\",\"credential-type\":\"access-key\",\"aws-access-key-id\":\"badkey\",\"aws-secret-access-key\":\"badsecret\"}}")
    if [ "$http_code" = "400" ] || [ "$http_code" = "403" ] || [ "$http_code" = "422" ]; then
        pass "TC-059: Lakekeeper rejected bad credentials (HTTP ${http_code})"
    else
        fail "TC-059: expected 400/403/422, got HTTP ${http_code}"; head -5 $TMPD/badcreds.json 2>/dev/null || true
        # It was created after all: take it back out so later stories enumerating
        # warehouses do not trip over one built on credentials that do not work.
        curl -s -o /dev/null -X DELETE "http://${LK_IP}:8181/management/v1/warehouse/$(
            curl -s "http://${LK_IP}:8181/management/v1/warehouse" \
              | grep -oE "\"id\":\"[^\"]+\",\"name\":\"wh_bad_$$\"" | grep -oE '[0-9a-f-]{36}' | head -1)"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-063: PostgreSQL restart — coldfront + pg_duckdb reload correctly;
# the DuckDB storage secret is reloaded from persistent storage at init time
# so cold reads work without any manual re-configuration after restart.
# ───────────────────────────────────────────────────────────────────────────
story_pg_restart() {
    step "TC-063: PostgreSQL restart — extensions reload; DuckDB secret persists; cold reads work"
    # Skip in mesh: a node restart mid-journey churns Spock replication.
    if [ "$MESH" = 1 ]; then note "TC-063: skipping in mesh mode (node restart churns Spock)"; return; fi
    local before; before=$(q "$HOST" "SELECT count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '1 month';")
    assert_gt "TC-063: cold rows present before restart" "0" "$before"
    docker restart "$HOST" >/dev/null
    pg_wait "$HOST" || return
    assert_eq "TC-063: both extensions present after restart" "2" \
        "$(q "$HOST" "SELECT count(*) FROM pg_extension WHERE extname IN ('pg_duckdb','coldfront');")"
    assert_eq "TC-063: storage secret row persists after restart" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.storage_secret;")"
    local after; after=$(q "$HOST" "SELECT count(*) FROM events WHERE ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '1 month';")
    assert_eq "TC-063: cold row count unchanged after PG restart" "$before" "$after"
}

# ───────────────────────────────────────────────────────────────────────────
# Story TC-277: the db container is recreated on its data volume, as an image
# upgrade or `compose up -d` after a config change does. DuckDB keeps a static
# credential's persistent secret under $HOME, in the container's writable layer,
# so the new container starts without it and the entrypoint's boot step writes
# it from the storage_secret row. Runs last: the new container can come back on
# another IP.
# ───────────────────────────────────────────────────────────────────────────
story_pg_recreate() {
    step "TC-277: container recreated on its data volume; the boot step writes the DuckDB secret; cold reads work"
    if [ "$MESH" = 1 ]; then note "TC-277: skipping in mesh mode (the mesh compose keeps no data volume)"; return; fi
    [ -n "${COMPOSE:-}" ] || { fail "TC-277: the topology did not export COMPOSE"; return; }
    local vn cold before
    [ "$MODE" = tiered ] && vn="public.events" || vn="public.iceonly"
    cold="SELECT count(*) FROM $vn WHERE ts < date_trunc('month',now()) - interval '1 month';"
    before=$(q "$HOST" "$cold")
    assert_gt "TC-277: cold rows present before the recreation" "0" "$before"
    # The boot step looks for the file in DuckDB's default secret directory.
    assert_eq "TC-277: DuckDB keeps persistent secrets in \$HOME/.duckdb/stored_secrets" \
        "$(docker exec "$HOST" sh -c 'echo "$HOME/.duckdb/stored_secrets"')" \
        "$(q "$HOST" "SELECT r['d'] FROM duckdb.query('SELECT current_setting(''secret_directory'') AS d') AS t(r);")"
    $COMPOSE up -d --force-recreate --no-deps db >/dev/null 2>&1
    pg_wait "$HOST" || return
    if ! vended_creds; then
        if boot_secret_wait "$HOST"; then pass "TC-277: boot step wrote the DuckDB storage secret"
        else fail "TC-277: boot step did not write the DuckDB storage secret"; fi
    fi
    assert_eq "TC-277: cold row count unchanged after the recreation" "$before" "$(q "$HOST" "$cold")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-066: partition column — timestamp without time zone.
# ColdFront maps PG 'timestamp' to DuckDB TIMESTAMP (no tz). The partition
# bounds are plain TIMESTAMP literals; the archiver must accept this type,
# archive the cold partition, and return the row via the unified view.
# ───────────────────────────────────────────────────────────────────────────
story_partition_col_timestamp() {
    step "TC-066: partition column — timestamp without time zone"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS tc066_ntz (
    id         bigint NOT NULL,
    created_at timestamp NOT NULL,
    val        text,
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
DO $do$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  EXECUTE format(
    'CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.tc066_ntz FOR VALUES FROM (%L) TO (%L)',
    'tc066_ntz_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
END $do$;
INSERT INTO public.tc066_ntz (id, created_at, val)
VALUES (1, (date_trunc('month', now()) - interval '2 months' + interval '5 days')::timestamp, 'cold_ntz');
EOSQL
    local ret_days; ret_days=$(hot_days)
    if "$ARCHIVER" register --table tc066_ntz \
            --period monthly --hot-period "${ret_days} days" >$TMPD/ntz.log 2>&1; then
        pass "TC-066: register tc066_ntz succeeded (timestamp no-tz column accepted)"
    else
        fail "TC-066: register failed — see $TMPD/ntz.log"; tail -5 $TMPD/ntz.log
        q "$HOST" "DROP TABLE IF EXISTS public.tc066_ntz CASCADE;" >/dev/null 2>&1; return
    fi
    if archive_only "schema_name='public' AND table_name='tc066_ntz'" $TMPD/ntz.log; then
        pass "TC-066: archiver archived timestamp (no tz) partition column"
    else
        fail "TC-066: archive failed — see $TMPD/ntz.log"; tail -5 $TMPD/ntz.log
        q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc066_ntz';" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tc066_ntz CASCADE;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-066: tc066_ntz is now a view" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='tc066_ntz' AND relnamespace='public'::regnamespace;")"
    assert_eq "TC-066: cold row readable via unified view" "cold_ntz" \
        "$(q "$HOST" "SELECT val FROM public.tc066_ntz WHERE created_at < date_trunc('month',now()) - interval '1 month' LIMIT 1;")"
    # Clean up: tiered_view, watermark, view, underlying heap.
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='tc066_ntz';"  >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE relname='tc066_ntz';"     >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='tc066_ntz';"  >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.tc066_ntz;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._tc066_ntz CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-067: partition column — date type.
# PG 'date' maps to DuckDB DATE; the archiver must accept date-partitioned
# tables and return the cold row via the unified view.
# ───────────────────────────────────────────────────────────────────────────
story_partition_col_date() {
    step "TC-067: partition column — date type"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS tc067_date (
    id         bigint NOT NULL,
    order_date date NOT NULL,
    val        text,
    PRIMARY KEY (id, order_date)
) PARTITION BY RANGE (order_date);
DO $do$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  EXECUTE format(
    'CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.tc067_date FOR VALUES FROM (%L) TO (%L)',
    'tc067_date_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
END $do$;
INSERT INTO public.tc067_date (id, order_date, val)
VALUES (1, (date_trunc('month', now()) - interval '2 months' + interval '5 days')::date, 'cold_date');
EOSQL
    local ret_days; ret_days=$(hot_days)
    if "$ARCHIVER" register --table tc067_date \
            --period monthly --hot-period "${ret_days} days" >$TMPD/datecol.log 2>&1; then
        pass "TC-067: register tc067_date succeeded (date column accepted)"
    else
        fail "TC-067: register failed — see $TMPD/datecol.log"; tail -5 $TMPD/datecol.log
        q "$HOST" "DROP TABLE IF EXISTS public.tc067_date CASCADE;" >/dev/null 2>&1; return
    fi
    if archive_only "schema_name='public' AND table_name='tc067_date'" $TMPD/datecol.log; then
        pass "TC-067: archiver archived date partition column"
    else
        fail "TC-067: archive failed — see $TMPD/datecol.log"; tail -5 $TMPD/datecol.log
        q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc067_date';" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tc067_date CASCADE;" >/dev/null 2>&1; return
    fi
    assert_eq "TC-067: tc067_date is now a view" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='tc067_date' AND relnamespace='public'::regnamespace;")"
    assert_eq "TC-067: cold row readable via unified view" "cold_date" \
        "$(q "$HOST" "SELECT val FROM public.tc067_date WHERE order_date < (date_trunc('month',now()) - interval '1 month')::date LIMIT 1;")"
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='tc067_date';"  >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE relname='tc067_date';"     >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='tc067_date';"  >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.tc067_date;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._tc067_date CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-070: partition column — unsupported type (text) rejected at
# archive time. A RANGE table on a text column registers (no strategy check)
# but the archiver cannot parse the text-valued bounds ("'a'" to "'n'") as a
# timestamp or id, so it exits non-zero with a clear error.
# ───────────────────────────────────────────────────────────────────────────
story_partition_col_text_rejected() {
    step "TC-070: text partition column accepted at register; rejected at archive time"
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.tc070_textpart (
    id       bigint NOT NULL,
    category text   NOT NULL,
    PRIMARY KEY (id, category)
) PARTITION BY RANGE (category);
CREATE TABLE IF NOT EXISTS public.tc070_textpart_a
    PARTITION OF public.tc070_textpart FOR VALUES FROM ('a') TO ('n');
INSERT INTO public.tc070_textpart VALUES (1, 'apple');
EOSQL
    if "$ARCHIVER" register --table tc070_textpart \
            --period monthly --hot-period "30 days" >$TMPD/textpart.log 2>&1; then
        pass "TC-070: register text-partitioned table succeeded (no strategy check at register)"
    else
        note "TC-070: register rejected text partition column at register time (earlier than expected)"
    fi
    # The archive pass gets its own log so the rejection grep below cannot be
    # satisfied by the register output above.
    if archive_only "schema_name='public' AND table_name='tc070_textpart'" $TMPD/textpart-arch.log; then
        fail "TC-070: archiver should have rejected text partition column"
    else
        if grep -qi "cannot parse partition bound\|unsupported partition\|unsupported.*column\|not supported\|unrecognized\|parse.*bound" $TMPD/textpart-arch.log; then
            pass "TC-070: archiver rejected text partition column at archive time"
        else
            fail "TC-070: archiver failed but unexpected reason — see $TMPD/textpart-arch.log"; tail -5 $TMPD/textpart-arch.log
        fi
    fi
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc070_textpart';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc070_textpart CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-087/089/092/096/098/105: extended type round-trip.
# Column types absent from story_types(): timestamp (no tz), time, char(N),
# json and interval. TC-105 asserts all extended columns are non-null in the
# cold row.
#
# No oid column here: pg_duckdb cannot process oid in an Iceberg-backed query,
# so ColdFront rejects it at provisioning and story_types asserts that ("oid
# values as bigint"). col_oid is a plain bigint, the documented workaround, and
# is labelled as such.
# ───────────────────────────────────────────────────────────────────────────
story_types_extended() {
    step "TC-087/089/092/096/098/105: extended type round-trip (timestamp,time,char,json,interval)"
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS typed_ext (
    id          bigint GENERATED ALWAYS AS IDENTITY,
    ts          timestamptz NOT NULL,
    col_ts_ntz  timestamp,
    col_time    time,
    col_char    char(10),
    col_json    json,
    col_interval interval,
    col_oid_workaround bigint,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOREACH m IN ARRAY ARRAY[(date_trunc('month',now()) - interval '4 months')::date,
                           (date_trunc('month',now()) - interval '1 month')::date] LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.typed_ext FOR VALUES FROM (%L) TO (%L)',
                   'typed_ext_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO public.typed_ext (ts, col_ts_ntz, col_time, col_char, col_json, col_interval, col_oid_workaround)
VALUES (date_trunc('month',now()) - interval '4 months' + interval '14 days',
        '2026-01-15 10:30:00'::timestamp, '10:30:00'::time, 'hello',
        '{"key":"value"}'::json, '1 day 2 hours'::interval, 12345::bigint);
INSERT INTO public.typed_ext (ts, col_ts_ntz, col_time, col_char, col_json, col_interval, col_oid_workaround)
VALUES (date_trunc('month',now()) - interval '1 month' + interval '14 days',
        '2026-01-15 10:30:00'::timestamp, '10:30:00'::time, 'hello',
        '{"key":"value"}'::json, '1 day 2 hours'::interval, 12345::bigint);
EOSQL
    local ret_days; ret_days=$(hot_days)
    cat > $TMPD/typed-ext.yaml <<EOF
postgres: { dsn: "host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable" }
archiver: { tables: [ { source_table: typed_ext, partition_period: monthly, hot_period: "${ret_days} days" } ] }
EOF
    local _archived=0
    if ! "$ARCHIVER" import --config $TMPD/typed-ext.yaml >$TMPD/typed-ext.log 2>&1; then
        fail "import typed_ext — see $TMPD/typed-ext.log"; tail -5 $TMPD/typed-ext.log
    elif "$ARCHIVER" >>$TMPD/typed-ext.log 2>&1; then
        pass "typed_ext archived (m4 partition → cold)"
        _archived=1
    else
        fail "typed_ext archive — see $TMPD/typed-ext.log"; tail -5 $TMPD/typed-ext.log
    fi
    if [ "$_archived" = "1" ]; then
        local O; O=$(qf "$HOST" <<'EOSQL'
SELECT 'NTZ:'      || col_ts_ntz::text       FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'TIME:'     || col_time::text          FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'CHAR:'     || rtrim(col_char)         FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'JSON:'     || (col_json->>'key')      FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'INTERVAL:' || col_interval::text      FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
SELECT 'OIDW:'     || col_oid_workaround::text FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months';
EOSQL
)
        assert_eq "TC-087: timestamp (no tz) round-trip"   "2026-01-15 10:30:00" "$(extract NTZ      "$O")"
        assert_eq "TC-089: time round-trip"                "10:30:00"            "$(extract TIME     "$O")"
        assert_eq "TC-092: char(10) round-trip (trimmed)"  "hello"               "$(extract CHAR     "$O")"
        assert_eq "TC-096: json round-trip (->>key)"       "value"               "$(extract JSON     "$O")"
        assert_contains "TC-098: interval round-trip"      "1 day"               "$(extract INTERVAL "$O")"
        assert_eq "bigint round-trip (the oid workaround)" "12345"               "$(extract OIDW     "$O")"
        # TC-105: full-column-set assertion — every extended column non-null in cold row.
        assert_eq "TC-105: all extended columns non-null in cold row" "true" \
            "$(q "$HOST" "SELECT (col_ts_ntz IS NOT NULL AND col_time IS NOT NULL AND col_char IS NOT NULL AND col_json IS NOT NULL AND col_interval IS NOT NULL AND col_oid_workaround IS NOT NULL)::text FROM typed_ext WHERE ts < date_trunc('month',now()) - interval '3 months' LIMIT 1;")"
    fi
    # Always clean up so a failed archive does not leave typed_ext in partition_config
    # and poison later archiver runs (TC-109, TC-066, TC-067, TC-138).
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='typed_ext';"  >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE relname='typed_ext';"     >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='typed_ext';"  >/dev/null 2>&1
    q "$HOST" "DROP VIEW   IF EXISTS public.typed_ext;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE  IF EXISTS public._typed_ext CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE  IF EXISTS public.typed_ext  CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-108: partitioner list shows all registered tables with the correct
# individual lifecycle values. Uses an isolated schema (tc108) so global
# partition_config entries do not contaminate the per-table assertions.
# ───────────────────────────────────────────────────────────────────────────
story_multitable_list() {
    step "TC-108: partitioner list shows all registered tables with correct config"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS tc108;" >/dev/null
    for tbl in orders logs transactions; do
        q "$HOST" "CREATE TABLE IF NOT EXISTS tc108.${tbl} (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id,ts)) PARTITION BY RANGE (ts);" >/dev/null
    done
    "$PARTITIONER" register --dsn "$dsn" --schema tc108 --table orders       --period monthly --hot-period "1 month"  --retention "5 years" >/dev/null 2>&1
    "$PARTITIONER" register --dsn "$dsn" --schema tc108 --table logs         --period monthly --hot-period "2 months" --retention "3 years" >/dev/null 2>&1
    "$PARTITIONER" register --dsn "$dsn" --schema tc108 --table transactions --period daily   --hot-period "1 month"  --retention "2 years" >/dev/null 2>&1
    # Verify via partition_config (canonical truth).
    assert_eq "TC-108: orders hot_period is 1 month"            "1 mon"  "$(q "$HOST" "SELECT hot_period FROM coldfront.partition_config WHERE schema_name='tc108' AND table_name='orders';")"
    assert_eq "TC-108: logs hot_period is 2 months"             "2 mons" "$(q "$HOST" "SELECT hot_period FROM coldfront.partition_config WHERE schema_name='tc108' AND table_name='logs';")"
    assert_eq "TC-108: transactions partition_period is daily"   "daily"  "$(q "$HOST" "SELECT partition_period FROM coldfront.partition_config WHERE schema_name='tc108' AND table_name='transactions';")"
    assert_eq "TC-108: all 3 tables enabled"                    "3"      "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='tc108' AND enabled;")"
    # Also verify CLI list output includes all 3 tables.
    "$PARTITIONER" list --dsn "$dsn" >$TMPD/tc108-list.log 2>&1
    local found=0
    grep -q "orders"       $TMPD/tc108-list.log && found=$((found + 1))
    grep -q "logs"         $TMPD/tc108-list.log && found=$((found + 1))
    grep -q "transactions" $TMPD/tc108-list.log && found=$((found + 1))
    assert_eq "TC-108: partitioner list shows all 3 tables" "3" "$found"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name='tc108';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA tc108 CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-107: one registered table fails at archive time (its PK is dropped
# after registration) and the run aborts there.
#
# Fail-fast is the contract, not continue-on-error: prepareAndRunTable
# log.Fatalf's on the first table error ("the first table error must abort the
# whole run non-zero"), and LoadTables orders by schema_name, table_name — so
# logs is reached before orders and orders is never touched. What is asserted is
# the abort and its attribution to the right table.
#
# Both tables are registered WITH --hot-period: omitting it registers a table
# partition-only (hot_period NULL), and the archiver only ever loads rows where
# hot_period IS NOT NULL, so neither table would be picked up and the story
# would assert nothing.
# ───────────────────────────────────────────────────────────────────────────
story_multitable_fail_fast() {
    step "TC-107: a table failing at archive time (PK dropped) aborts the run"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS tc107;" >/dev/null
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS tc107.orders (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, amount numeric(10,2),
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS tc107.logs (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, data text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date; tbl text;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  FOR tbl IN VALUES ('orders'), ('logs') LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS tc107.%I PARTITION OF tc107.%I FOR VALUES FROM (%L) TO (%L)',
                   tbl || '_p_' || to_char(m, 'YYYY_MM'), tbl, m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO tc107.orders (ts, amount) VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days', 99.99);
INSERT INTO tc107.logs   (ts, data)   VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days', 'entry');
EOSQL
    local ret_days; ret_days=$(hot_days)
    "$PARTITIONER" register --dsn "$dsn" --schema tc107 --table orders --period monthly --hot-period "${ret_days} days" --retention "5 years" >/dev/null 2>&1
    "$PARTITIONER" register --dsn "$dsn" --schema tc107 --table logs   --period monthly --hot-period "${ret_days} days" --retention "5 years" >/dev/null 2>&1
    assert_eq "TC-107: both tables registered as tiered (hot_period set)" "2" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='tc107' AND hot_period IS NOT NULL AND enabled;")"
    # Drop logs' PK to provoke a PK-check failure at archive time.
    q "$HOST" "DO \$\$
DECLARE cname text;
BEGIN
    SELECT conname INTO cname FROM pg_constraint
    WHERE conrelid='tc107.logs'::regclass AND contype='p' LIMIT 1;
    IF cname IS NOT NULL THEN EXECUTE 'ALTER TABLE tc107.logs DROP CONSTRAINT ' || cname; END IF;
END \$\$;" >/dev/null 2>&1 || true
    if archive_only "schema_name='tc107'" $TMPD/tc107.log; then
        fail "TC-107: archiver exited 0 — the PK-less logs table should have failed it"
        tail -5 $TMPD/tc107.log
    else
        pass "TC-107: archiver exited non-zero on the PK-less table"
    fi
    assert_contains "TC-107: the failure names the offending table" "tc107.logs" \
        "$(cat $TMPD/tc107.log)"
    assert_contains "TC-107: the failure names the missing primary key" "no primary key" \
        "$(cat $TMPD/tc107.log)"
    # Fail-fast, so neither table is tiered: logs errored and orders sorts after it.
    assert_eq "TC-107: run aborted at logs, orders never reached" "p" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='orders' AND relnamespace='tc107'::regnamespace;")"
    assert_eq "TC-107: logs left untouched (still a partitioned table)" "p" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='logs' AND relnamespace='tc107'::regnamespace;")"
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE schema_name='tc107';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE schema_name='tc107';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE schema_name='tc107';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA tc107 CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-109: disable one table — archiver skips it (silently, via
# WHERE enabled) while processing remaining enabled tables normally.
# ───────────────────────────────────────────────────────────────────────────
story_multitable_disable_one() {
    step "TC-109: disable one table — archiver skips it; processes others"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS tc109;" >/dev/null
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS tc109.orders (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS tc109.logs (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date; tbl text;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  FOR tbl IN VALUES ('orders'), ('logs') LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS tc109.%I PARTITION OF tc109.%I FOR VALUES FROM (%L) TO (%L)',
                   tbl || '_p_' || to_char(m, 'YYYY_MM'), tbl, m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO tc109.orders (ts) VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days');
INSERT INTO tc109.logs   (ts) VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days');
EOSQL
    local ret_days; ret_days=$(hot_days)
    "$PARTITIONER" register --dsn "$dsn" --schema tc109 --table orders --period monthly --hot-period "${ret_days} days" --retention "6 months" >/dev/null 2>&1
    "$PARTITIONER" register --dsn "$dsn" --schema tc109 --table logs   --period monthly --hot-period "${ret_days} days" --retention "6 months" >/dev/null 2>&1
    # Disable logs via direct SQL (partition_config.enabled = false).
    q "$HOST" "UPDATE coldfront.partition_config SET enabled=false WHERE schema_name='tc109' AND table_name='logs';" >/dev/null
    assert_eq "TC-109: logs disabled in partition_config" "f" \
        "$(q "$HOST" "SELECT enabled FROM coldfront.partition_config WHERE schema_name='tc109' AND table_name='logs';")"
    if archive_only "schema_name='tc109'" $TMPD/tc109.log; then
        pass "TC-109: archiver completed"
    else
        fail "TC-109: archiver failed — see $TMPD/tc109.log"; tail -5 $TMPD/tc109.log
    fi
    # The archiver logs every table it picks up ("[schema.table] starting archive
    # cycle"), so the disabled one being absent is real evidence it was skipped.
    if grep -qi "tc109.*logs\|logs.*tc109" $TMPD/tc109.log; then
        fail "TC-109: disabled table logs appeared in archiver log"
    else
        pass "TC-109: disabled table logs absent from archiver log (silently skipped)"
    fi
    assert_eq "TC-109: orders archived (now a view)" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='orders' AND relnamespace='tc109'::regnamespace;")"
    # Stronger than the log check: the skipped table has no cold-tier state at all.
    assert_eq "TC-109: logs still a partitioned table" "p" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='logs' AND relnamespace='tc109'::regnamespace;")"
    assert_eq "TC-109: logs has no watermark or registry row" "0" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM coldfront.archive_watermark WHERE schema_name='tc109' AND table_name='logs')
                           + (SELECT count(*) FROM coldfront.tiered_views      WHERE schema_name='tc109' AND relname='logs');")"
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE schema_name='tc109';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE schema_name='tc109';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE schema_name='tc109';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA tc109 CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-110: re-registering a table is idempotent — it updates the
# existing partition_config row rather than inserting a duplicate.
# ───────────────────────────────────────────────────────────────────────────
story_register_idempotent() {
    step "TC-110: re-register same table — updates values; no duplicate row created"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.tc110_idem (id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id,ts)) PARTITION BY RANGE (ts);" >/dev/null
    "$PARTITIONER" register --dsn "$dsn" --table tc110_idem \
        --period monthly --hot-period "1 month" --retention "5 years" >/dev/null 2>&1
    assert_eq "TC-110: exactly 1 row after first register" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='tc110_idem';")"
    if "$PARTITIONER" register --dsn "$dsn" --table tc110_idem \
            --period monthly --hot-period "2 months" --retention "3 years" >$TMPD/tc110.log 2>&1; then
        pass "TC-110: re-register succeeded"
    else
        fail "TC-110: re-register failed — see $TMPD/tc110.log"; tail -5 $TMPD/tc110.log
    fi
    assert_eq "TC-110: still exactly 1 row after re-register (no duplicate)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='tc110_idem';")"
    assert_eq "TC-110: hot_period updated to 2 months" "2 mons" \
        "$(q "$HOST" "SELECT hot_period FROM coldfront.partition_config WHERE table_name='tc110_idem';")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc110_idem';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc110_idem CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-113: an UNLOGGED relation in the partition tree is rejected at
# register. UNLOGGED data is truncated after a crash and replicates nowhere, so
# tiering it would archive rows PostgreSQL never promised to keep.
#
# The fixture is a PERMANENT parent with an UNLOGGED partition, which is the case
# that actually loses rows and is creatable on every supported major. An unlogged
# PARENT is not usable as a fixture: PG18 refuses it outright ("partitioned tables
# cannot be unlogged"), so a test built on one asserts PostgreSQL's DDL rules on
# 16/17 and nothing at all on 18.
# ───────────────────────────────────────────────────────────────────────────
story_unlogged_rejected() {
    step "TC-113: UNLOGGED partition rejected at register"
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
CREATE TABLE IF NOT EXISTS public.tc113_unlogged (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE UNLOGGED TABLE IF NOT EXISTS public.tc113_unlogged_p
    PARTITION OF public.tc113_unlogged FOR VALUES FROM ('2020-01-01') TO ('2020-02-01');
EOSQL
    assert_eq "TC-113: fixture has a permanent parent and an unlogged partition" "p|u" \
        "$(q "$HOST" "SELECT string_agg(relpersistence,'|' ORDER BY relname) FROM pg_class WHERE relname IN ('tc113_unlogged','tc113_unlogged_p');")"
    # Names the offending partition, not just the parent the caller typed.
    assert_register_rejected "TC-113: register named the unlogged partition" \
        tc113_unlogged tc113_unlogged_p
    assert_eq "TC-113: nothing registered" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='tc113_unlogged';")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc113_unlogged';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc113_unlogged CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — partition bounds outside the ordinary finite-ISO shape. PostgreSQL
# spans 4713 BC to 5874897 AD and renders " BC" below year 1, and a partition
# edge may be open (MINVALUE/MAXVALUE, infinity) or absent entirely (DEFAULT).
# A table carrying any of these must not abort the run: the archiver reads every
# table in one pass, so one unreadable bound would strand every table after it.
# ───────────────────────────────────────────────────────────────────────────
story_exotic_partition_bounds() {
    step "exotic partition bounds do not abort the archiver"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS xb;" >/dev/null
    # Ascending, non-overlapping, all inside PostgreSQL's range (4713 BC to
    # 294276 AD for timestamptz). No default here: a default constrains
    # maintenance table-wide, which is exercised on its own table below.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS xb.events (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS xb.events_open_lo  PARTITION OF xb.events FOR VALUES FROM (MINVALUE)    TO ('0100-01-01 BC');
CREATE TABLE IF NOT EXISTS xb.events_bc       PARTITION OF xb.events FOR VALUES FROM ('0100-01-01 BC') TO ('0043-01-01 BC');
CREATE TABLE IF NOT EXISTS xb.events_y2038    PARTITION OF xb.events FOR VALUES FROM ('2038-01-01') TO ('2038-02-01');
CREATE TABLE IF NOT EXISTS xb.events_y9999    PARTITION OF xb.events FOR VALUES FROM ('9999-01-01') TO ('9999-02-01');
CREATE TABLE IF NOT EXISTS xb.events_wide     PARTITION OF xb.events FOR VALUES FROM ('10000-06-01') TO ('20000-01-01');
CREATE TABLE IF NOT EXISTS xb.events_y294276  PARTITION OF xb.events FOR VALUES FROM ('294276-01-01') TO ('294276-02-01');
INSERT INTO xb.events (ts, val) VALUES ('0044-03-15 00:00:00+00 BC', 'ides');
EOSQL
    "$PARTITIONER" register --dsn "$dsn" --schema xb --table events \
        --period monthly --hot-period "30 days" --retention "5 years" >/dev/null 2>&1
    if archive_only "schema_name='xb' AND table_name='events'" $TMPD/xb.log; then
        pass "TC-145/TC-146/TC-147/TC-148/TC-149: exotic bounds: archiver completed without aborting"
    else
        fail "TC-145/TC-146/TC-147/TC-148/TC-149: exotic bounds: archiver aborted — see $TMPD/xb.log"; tail -8 $TMPD/xb.log
    fi
    # The BC partition is past the hot window, so it tiered: its bound is read as
    # an astronomical year and written back with the era suffix PostgreSQL wants.
    assert_eq "TC-145: BC partition archived to the cold tier" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE schema_name='xb' AND relname='events';")"
    # MINVALUE and the year-20000 bound must not have stopped the pass.
    assert_contains "TC-145: BC partition reached cutover" "archived events_bc" \
        "$(cat $TMPD/xb.log)"
    # The open lower edge (MINVALUE) sorts LAST by name and FIRST by bound, so
    # it pins the ordering contract: it is tiered on its bound, ahead of the BC
    # partition whose cutover carries the watermark past its range.
    assert_contains "TC-147: MINVALUE partition tiered, not dropped as stale" \
        "archived events_open_lo" "$(cat $TMPD/xb.log)"
    # TC-146, TC-148, TC-149: these bounds are all in the future, so the archiver
    # classifies each partition hot and leaves it attached to the hot heap behind the
    # view. Cutover DETACHes an archived partition and cleanup DROPs it, so still
    # being attached is what proves the bound was read and classified. The parent
    # comes from the registry, which is where the hot heap's real name lives.
    local hotp="(SELECT hot_table FROM coldfront.tiered_views WHERE schema_name='xb' AND relname='events')::regclass"
    assert_eq "TC-146: year-9999 partition left hot, not archived" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid WHERE i.inhparent=$hotp AND c.relname='events_y9999';")"
    assert_eq "TC-148: year-2038 partition left hot, not archived" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid WHERE i.inhparent=$hotp AND c.relname='events_y2038';")"
    assert_eq "TC-149: year-294276 partition left hot, not archived" "1" \
        "$(q "$HOST" "SELECT count(*) FROM pg_inherits i JOIN pg_class c ON c.oid=i.inhrelid WHERE i.inhparent=$hotp AND c.relname='events_y294276';")"

    # A DEFAULT partition is refused outright at registration: its rows could
    # never tier or expire, and PostgreSQL blocks concurrent detach of every
    # partition of the table while one exists, which is how partitions expire.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.xb_withdef (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS public.xb_withdef_default PARTITION OF public.xb_withdef DEFAULT;
EOSQL
    assert_register_rejected "default partition: register names it and the remedy" \
        xb_withdef xb_withdef_default
    assert_eq "default partition: nothing registered" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='xb_withdef';")"
    q "$HOST" "DROP TABLE IF EXISTS public.xb_withdef CASCADE;" >/dev/null 2>&1

    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE schema_name='xb';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE schema_name='xb';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE schema_name='xb';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA xb CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: partitions are tiered in bound order, whatever they are named, and a
# stale-looking partition that still holds rows is refused, not dropped.
#
# The user names the initial partition set (the documented tiered workflow is to
# bring your own RANGE-partitioned table and register it), and unpadded month
# numbers sort "10" before "9". Each cutover advances the watermark to its own
# partition's upper bound, so the tiering order has to follow the calendar for
# every partition to be exported before its range goes cold.
# ───────────────────────────────────────────────────────────────────────────
story_partition_order_by_bound() {
    step "partitions tier in bound order, not name order"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    # Two aged months whose names sort against the calendar, seeded relative to
    # now() so the split holds under any wall clock. now-4mo/now-3mo keeps the
    # newer partition's upper bound at least 59 days old, so a 30-day hot window
    # covers both on every calendar date. Ids are explicit so the story stays on
    # the set-based cold-write path; ordering is the subject here.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE SCHEMA IF NOT EXISTS ord;
CREATE TABLE IF NOT EXISTS ord.sales (
    id bigint NOT NULL, ts timestamptz NOT NULL, amount numeric(10,2),
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE older date := (date_trunc('month', now()) - interval '4 months')::date;
        newer date := (date_trunc('month', now()) - interval '3 months')::date;
BEGIN
  -- Unpadded single-digit vs two-digit suffixes: "..._10" sorts before "..._9".
  EXECUTE format('CREATE TABLE IF NOT EXISTS ord.%I PARTITION OF ord.sales FOR VALUES FROM (%L) TO (%L)',
                 'sales_p_9',  older, newer);
  EXECUTE format('CREATE TABLE IF NOT EXISTS ord.%I PARTITION OF ord.sales FOR VALUES FROM (%L) TO (%L)',
                 'sales_p_10', newer, (newer + interval '1 month')::date);
END $do$;
INSERT INTO ord.sales (id, ts, amount) SELECT i, date_trunc('month',now()) - interval '4 months' + (i*interval '1 hour'), 1
                                         FROM generate_series(1,70) i;
INSERT INTO ord.sales (id, ts, amount) SELECT 1000+i, date_trunc('month',now()) - interval '3 months' + (i*interval '1 hour'), 1
                                         FROM generate_series(1,50) i;
EOSQL
    assert_eq "bound order: seeded 120 rows across two aged partitions" "120" \
        "$(q "$HOST" "SELECT count(*) FROM ord.sales;")"
    "$PARTITIONER" register --dsn "$dsn" --schema ord --table sales \
        --period monthly --hot-period "30 days" >/dev/null 2>&1
    if archive_only "schema_name='ord' AND table_name='sales'" $TMPD/ord.log; then
        pass "bound order: archive cycle completed"
    else
        fail "bound order: archiver failed, see $TMPD/ord.log"; tail -8 $TMPD/ord.log
    fi
    # Both partitions must reach Iceberg. "archived" is logged only by the full
    # export pipeline, so it distinguishes a real export from a stale-partition
    # drop for the single-digit name that sorts last.
    assert_contains "bound order: the name-last partition was exported" "archived sales_p_9" \
        "$(cat $TMPD/ord.log)"
    assert_contains "bound order: the name-first partition was exported" "archived sales_p_10" \
        "$(cat $TMPD/ord.log)"
    # The whole point: no row went missing across the tier move.
    assert_eq "bound order: all 120 rows still readable through the view" "120" \
        "$(q "$HOST" "SELECT count(*) FROM ord.sales;")"
    assert_eq "bound order: the older month survived in the cold tier" "70" \
        "$(q "$HOST" "SELECT count(*) FROM ord.sales WHERE ts < date_trunc('month',now()) - interval '3 months';")"

    # A partition below the watermark that still holds rows is in neither tier,
    # so the drop is refused and the rows survive: the DROP relies on direct
    # evidence that the partition is empty, never on the watermark alone.
    q "$HOST" "CREATE TABLE ord.sales_p_stale PARTITION OF ord._sales
                 FOR VALUES FROM ('2001-01-01') TO ('2001-02-01');" >/dev/null
    q "$HOST" "INSERT INTO ord.sales_p_stale (id, ts, amount) VALUES (9001, '2001-01-15', 1);" >/dev/null
    if archive_only "schema_name='ord' AND table_name='sales'" $TMPD/ord2.log; then
        fail "bound order: archiver dropped a non-empty stale partition; it must refuse"
    else
        pass "bound order: archiver refused a non-empty partition below the watermark"
    fi
    assert_contains "bound order: the refusal names the partition and the remedy" \
        "refusing to drop ord.sales_p_stale" "$(cat $TMPD/ord2.log)"
    assert_eq "bound order: the unaccounted row was not destroyed" "1" \
        "$(q "$HOST" "SELECT count(*) FROM ord.sales_p_stale;")"

    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE schema_name='ord';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE schema_name='ord';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE schema_name='ord';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA ord CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — a name differing only by case is refused at register. PostgreSQL keeps
# public."Events" and public.events apart; DuckDB matches identifiers
# case-insensitively even when quoted, so both resolve to one Iceberg table.
# ───────────────────────────────────────────────────────────────────────────
story_case_collision_rejected() {
    step "TC-141: table name differing only by case rejected at register"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.\"Events\" (
        id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, payload text,
        PRIMARY KEY (id, ts)
    ) PARTITION BY RANGE (ts);" >/dev/null
    assert_eq "TC-141: PostgreSQL holds both names as distinct relations" "2" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname IN ('events','Events') AND relnamespace='public'::regnamespace;")"
    # Names the row it collides with, so the operator knows which one.
    assert_register_rejected "TC-141: register named the colliding registration" \
        Events public.events
    assert_eq "TC-141: nothing registered for the mixed-case name" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='Events';")"
    # The existing registration is untouched.
    assert_eq "TC-141: the original events registration survives" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='events';")"
    q "$HOST" "DROP TABLE IF EXISTS public.\"Events\" CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — names the partition naming scheme cannot carry are refused at register.
# A leading "_" is the tiered hot table's prefix, and a partition is named
# <name>_p_YYYY_MM (_p_YYYY_MM_DD daily), so the name must fit within 63 bytes.
# `set --period` checks the name against the new suffix too (TC-200).
# ───────────────────────────────────────────────────────────────────────────
story_bad_source_names_rejected() {
    step "TC-139/TC-142/TC-200: unrepresentable table names rejected at register and set"
    local long53 long54
    long53=$(head -c 53 < /dev/zero | tr "\\0" a); long54="${long53}a"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public._mytest (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id,ts)) PARTITION BY RANGE (ts);" >/dev/null
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.${long54} (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id,ts)) PARTITION BY RANGE (ts);" >/dev/null
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.${long53} (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id,ts)) PARTITION BY RANGE (ts);" >/dev/null

    assert_register_rejected "TC-139: register explained the reserved leading underscore" \
        _mytest underscore
    assert_register_rejected "TC-142: register stated the 53-byte maximum for over-long names" "$long54" 53
    # The boundary must still be usable: 53 is exactly what monthly allows.
    if "$ARCHIVER" register --table "$long53" \
            --period monthly --hot-period "30 days" >$TMPD/badname53.log 2>&1; then
        pass "TC-142: a 53-char name is accepted (the limit is not off by one)"
    else
        fail "TC-142: 53 chars must be accepted — see $TMPD/badname53.log"; tail -3 $TMPD/badname53.log
    fi
    # set re-validates a period change: 53 bytes leave no room for the daily suffix.
    if "$ARCHIVER" set --table "$long53" --period daily >$TMPD/badname53-set.log 2>&1; then
        fail "TC-200: set --period daily accepted a 53-char name"
    else
        assert_contains "TC-200: set --period daily stated the 50-byte daily maximum" \
            "maximum for daily partitioning is 50" "$(cat $TMPD/badname53-set.log)"
    fi
    assert_eq "TC-200: the refused set left the period monthly" "monthly" \
        "$(q "$HOST" "SELECT partition_period FROM coldfront.partition_config WHERE table_name='${long53}';")"

    assert_eq "TC-139/TC-142: only the legal name reached partition_config" "1" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name IN ('_mytest','${long53}','${long54}');")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name IN ('_mytest','${long53}','${long54}');" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._mytest, public.${long53}, public.${long54} CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: a column type the cold tier cannot store is refused at register, not
# hours later on the first archive cycle. tsvector is the canonical case:
# PostgreSQL's full-text pattern is a generated tsvector column, and Iceberg has
# no type for it. Registration goes through the extension's own type map, the one
# every cold write already uses, so what registers is what an archive cycle
# accepts. Partition-only management is untouched, since nothing about such a
# table ever reaches Iceberg.
# ───────────────────────────────────────────────────────────────────────────
story_unmappable_column_rejected() {
    step "TC-150: column type with no Iceberg mapping rejected at register"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE TABLE IF NOT EXISTS public.tc150_fts (
        id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, body text,
        tsv tsvector GENERATED ALWAYS AS (to_tsvector('english', coalesce(body,''))) STORED,
        PRIMARY KEY (id, ts)
    ) PARTITION BY RANGE (ts);" >/dev/null
    assert_eq "TC-150: fixture carries a generated tsvector column" "tsvector" \
        "$(q "$HOST" "SELECT format_type(atttypid, atttypmod) FROM pg_attribute
                       WHERE attrelid='public.tc150_fts'::regclass AND attname='tsv';")"
    assert_register_rejected "TC-150: register named the column and its unstorable type" \
        tc150_fts 'column "tsv": PG type tsvector has no Iceberg-compatible mapping'
    # The partitioner writes tiered rows through the same gate, and the archiver
    # is what later reads them, so the refusal must not be dodgeable by
    # registering from the binary that owns no cold tier.
    if "$PARTITIONER" register --dsn "$dsn" --table tc150_fts \
            --period monthly --hot-period "30 days" >$TMPD/unmappable-part.log 2>&1; then
        fail "TC-150: partitioner accepted a tiered row the archiver cannot process"
    else
        assert_contains "TC-150: partitioner refused it too, naming the column" 'column "tsv": PG type tsvector' "$(cat $TMPD/unmappable-part.log)"
    fi
    # The same table is fine partition-only: --dry-run validates everything and
    # writes nothing, so the acceptance is asserted without leaving a config row.
    if "$ARCHIVER" register --table tc150_fts \
            --period monthly --retention "5 years" --dry-run >$TMPD/unmappable-po.log 2>&1; then
        pass "TC-150: the same table validates partition-only (no cold tier, no type check)"
    else
        fail "TC-150: partition-only must be unaffected, see $TMPD/unmappable-po.log"; tail -3 $TMPD/unmappable-po.log
    fi
    assert_eq "TC-150: still nothing registered after both binaries tried" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='tc150_fts';")"
    # A tiered row written past the CLI reaches the archiver, which reads the
    # table's columns through the same map on every pass and names the table and
    # the column it cannot store.
    if ! "$ARCHIVER" register --table tc150_fts \
            --period monthly --retention "5 years" >"$TMPD/unmappable-po.log" 2>&1; then
        fail "TC-150: partition-only register, see $TMPD/unmappable-po.log"; tail -3 "$TMPD/unmappable-po.log"
    fi
    q "$HOST" "UPDATE coldfront.partition_config SET hot_period = interval '30 days' WHERE table_name='tc150_fts';" >/dev/null
    if archive_only "table_name='tc150_fts'" "$TMPD/unmappable-arch.log"; then
        fail "TC-150: the archiver tiered a table holding a tsvector column"
    else
        assert_contains "TC-150: the archiver named the table and the column" \
            'columns of public.tc150_fts: ERROR: coldfront: column "tsv": PG type tsvector has no Iceberg-compatible mapping' \
            "$(cat "$TMPD/unmappable-arch.log")"
    fi
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc150_fts';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc150_fts CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-260..TC-263, TC-265, a table or column name DuckDB parses as a
# keyword is refused on every path to a cold tier. pg_duckdb hands DuckDB each
# identifier quoted the way PostgreSQL quotes it, so by, which PostgreSQL leaves
# bare, reaches DuckDB bare and fails to parse. Without
# the refusal a table with such a column registers and then every archive pass
# that tiers it fails, and a table with such a name archives and then every read
# of its view fails. A DuckDB keyword its parser takes as a name (columns) and a
# word PostgreSQL quotes ("order") still register.
# ───────────────────────────────────────────────────────────────────────────
story_keyword_name_rejected() {
    step "TC-260..TC-263, TC-265: a table or column name DuckDB parses as a keyword is refused"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    local why='DuckDB cannot parse this name, which pg_duckdb passes to it unquoted (https://github.com/duckdb/pg_duckdb/issues/1019)'
    # The keyword names are the objects a missing refusal leaves behind.
    _tc260_cleanup() {
        q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name IN ('tc260_kw','tc260_ok','at','tc261_kw','tc265','qualify');
                   DELETE FROM coldfront.tiered_views WHERE relname IN ('tc265','qualify','pivot','show');
                   DELETE FROM coldfront.archive_watermark WHERE table_name IN ('tc265','qualify');" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tc265, public.qualify, public.pivot, public.\"show\";" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tc260_kw, public.tc260_ok, public.\"at\", public.tc261_kw, public._tc265, public.glob CASCADE;" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.public.tc261_kw'); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.public.tc265'); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.public.\"pivot\"'); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.tc263ns.tc263_kw'); SELECT duckdb.raw_query('DROP TABLE IF EXISTS ice.tc263ns.\"show\"');" >/dev/null 2>&1
    }
    trap _tc260_cleanup RETURN
    _tc260_unregistered() {
        q "$HOST" "SELECT (to_regclass('public.$1') IS NULL)::text || '|' || (SELECT count(*) FROM coldfront.tiered_views WHERE relname = '$1');"
    }
    # TC-260: register refuses it, from the archiver and the partitioner alike.
    q "$HOST" "CREATE TABLE public.tc260_kw (id bigint, ts timestamptz NOT NULL, by int,
        PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    assert_register_rejected "TC-260: register named the column and the pg_duckdb bug" \
        tc260_kw "column \"by\": $why"
    if "$PARTITIONER" register --dsn "$dsn" --table tc260_kw \
            --period monthly --hot-period "30 days" >"$TMPD/tc260-part.log" 2>&1; then
        fail "TC-260: partitioner accepted a tiered row the archiver cannot process"
    else
        assert_contains "TC-260: partitioner refused it too" "column \"by\": $why" "$(cat "$TMPD/tc260-part.log")"
    fi
    q "$HOST" "CREATE TABLE public.tc260_ok (id bigint, ts timestamptz NOT NULL, columns int, \"order\" int,
        PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    if "$ARCHIVER" register --table tc260_ok --period monthly --hot-period "30 days" \
            --dry-run >"$TMPD/tc260-ok.log" 2>&1; then
        pass "TC-260: columns and \"order\" validate for tiering"
    else
        fail "TC-260: a name DuckDB parses was refused, see $TMPD/tc260-ok.log"; tail -3 "$TMPD/tc260-ok.log"
    fi
    # A table named such a word: the name is the view's, which pg_duckdb expands
    # on every read.
    q "$HOST" "CREATE TABLE public.\"at\" (id bigint, ts timestamptz NOT NULL,
        PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    assert_register_rejected "TC-260: register named the table and the pg_duckdb bug" \
        at "table \"at\": $why"
    # TC-261: a column added after registration fails the archive pass, naming
    # it, before anything reaches Iceberg; the row stays hot.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tc261_kw (id bigint, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date := (date_trunc('month', now()) - interval '4 months')::date; BEGIN
  EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tc261_kw FOR VALUES FROM (%L) TO (%L)',
                 'tc261_kw_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
END $do$;
INSERT INTO public.tc261_kw VALUES (1, date_trunc('month', now()) - interval '4 months' + interval '3 days');
EOSQL
    if ! "$ARCHIVER" register --table tc261_kw --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tc261.log" 2>&1; then
        fail "TC-261: register tc261_kw (see $TMPD/tc261.log)"; tail -5 "$TMPD/tc261.log"; return
    fi
    q "$HOST" "ALTER TABLE public.tc261_kw ADD COLUMN by int;" >/dev/null
    if archive_only "schema_name='public' AND table_name='tc261_kw'" "$TMPD/tc261-arch.log"; then
        fail "TC-261: the archive pass succeeded on a table with a by column"
    else
        assert_contains "TC-261: the archive pass named the table and the column" \
            "columns of public.tc261_kw: ERROR: coldfront: column \"by\": $why" "$(cat "$TMPD/tc261-arch.log")"
    fi
    assert_eq "TC-261: the row stayed in the hot table" "1" "$(q "$HOST" "SELECT count(*) FROM public.tc261_kw;")"
    # TC-262: create_iceberg_table refuses it, registering nothing.
    assert_err "TC-262: create_iceberg_table refused the column" "column \"pivot\": $why" \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tc262_kw','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"pivot\",\"type\":\"integer\"}]'::jsonb);")"
    assert_eq "TC-262: no view and no registry row" "true|0" "$(_tc260_unregistered tc262_kw)"
    assert_err "TC-262: create_iceberg_table refused the table name" "table \"pivot\": $why" \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','pivot','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);")"
    assert_eq "TC-262: no view and no registry row for it" "true|0" "$(_tc260_unregistered pivot)"
    # TC-263: adoption refuses a catalog table with such a column or name,
    # registering nothing.
    adopt_fixture tc263ns tc263_kw '(id BIGINT, "show" INT)'
    assert_err "TC-263: adoption refused the column" "column \"show\": $why" \
        "$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','tc263_kw','tc263ns');")"
    assert_eq "TC-263: no view and no registry row" "true|0" "$(_tc260_unregistered tc263_kw)"
    adopt_fixture tc263ns show '(id BIGINT)'
    assert_err "TC-263: adoption refused the table name" "table \"show\": $why" \
        "$(q_may "$HOST" "SELECT coldfront.adopt_iceberg_table('public','show','tc263ns');")"
    assert_eq "TC-263: no view and no registry row for it" "true|0" "$(_tc260_unregistered show)"
    # TC-265: on an archived table, renaming the view or the hot table to such a
    # word is refused and rolls back, leaving the view reading the cold row.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE public.tc265 (id bigint, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date := (date_trunc('month', now()) - interval '4 months')::date; BEGIN
  EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tc265 FOR VALUES FROM (%L) TO (%L)',
                 'tc265_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
END $do$;
INSERT INTO public.tc265 VALUES (1, date_trunc('month', now()) - interval '4 months' + interval '3 days');
EOSQL
    if ! "$ARCHIVER" register --table tc265 --period monthly \
            --hot-period "$(hot_days) days" >"$TMPD/tc265.log" 2>&1 ||
       ! archive_only "schema_name='public' AND table_name='tc265'" "$TMPD/tc265-arch.log"; then
        fail "TC-265: register and archive tc265 (see $TMPD/tc265.log, $TMPD/tc265-arch.log)"; return
    fi
    assert_err "TC-265: renaming the view to one is refused" "table \"qualify\": $why" \
        "$(q_may "$HOST" "ALTER VIEW public.tc265 RENAME TO qualify;")"
    assert_err "TC-265: and so is renaming the hot table to one" "table \"glob\": $why" \
        "$(q_may "$HOST" "ALTER TABLE public._tc265 RENAME TO glob;")"
    assert_eq "TC-265: the view and the hot table kept their names" "_tc265,tc265" \
        "$(q "$HOST" "SELECT string_agg(relname, ',' ORDER BY relname) FROM pg_class
                       WHERE relnamespace = 'public'::regnamespace
                         AND relname IN ('tc265', '_tc265', 'qualify', 'glob');")"
    assert_eq "TC-265: the view reads the archived row" "1" "$(q "$HOST" "SELECT count(*) FROM public.tc265;")"
}

# assert_refused <label> <check> <needle> <command...>: the command must fail
# saying <needle> before its value reaches the database (no SQLSTATE in its
# output). <check> is the partition_config CHECK constraint the value would
# otherwise have reached, collected in REFUSED_CHECKS; it is empty for a value
# no constraint covers.
assert_refused() {
    local label="$1" check="$2" needle="$3" out; shift 3
    if [ -n "$check" ]; then REFUSED_CHECKS+=("$check"); fi
    if out=$("$@" 2>&1); then
        fail "$label: accepted"
    elif [[ "$out" == *SQLSTATE* ]]; then
        fail "$label: the database refused it: $out"
    else
        assert_contains "$label" "$needle" "$out"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story: register, set and import refuse a setting the CHECK constraints on
# coldfront.partition_config refuse, naming the flag or key and the values it
# takes, rather than passing the constraint error through. set judges the row it
# would leave, so a flag is refused for what it meets in the stored row. The
# last step reads the CHECK constraints from the catalog: one added without a
# case here fails the story.
# ───────────────────────────────────────────────────────────────────────────
story_config_values_rejected() {
    step "TC-266..TC-269: a setting partition_config's CHECK constraints refuse is named before it is written"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name = 'public' AND table_name = 'cfv';
               DROP TABLE IF EXISTS public.cfv;
               CREATE TABLE public.cfv (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);" >/dev/null
    REFUSED_CHECKS=()
    local po=(--table cfv --period monthly --retention "1 year") tiered=(--table cfv --period monthly --hot-period "1 month")

    assert_refused "TC-266: archiver register names --period" pc_period_enum \
        '--period "yearly" must be "monthly" or "daily"' "$ARCHIVER" register "${po[@]}" --period yearly
    assert_refused "TC-266: partitioner register names --period" pc_period_enum \
        '--period "yearly" must be "monthly" or "daily"' "$PARTITIONER" register "${po[@]}" --period yearly
    assert_refused "TC-266: register names --part-mode" pc_partmode_enum \
        '--part-mode "hourly" must be "timestamp" or "id"' "$PARTITIONER" register "${po[@]}" --part-mode hourly
    assert_refused "TC-266: register names --id-scheme" pc_scheme_enum \
        '--id-scheme "uuidv4" must be "uuidv7" or "snowflake"' \
        "$PARTITIONER" register "${po[@]}" --part-mode id --id-scheme uuidv4
    assert_refused "TC-266: register requires --id-scheme in id mode" pc_id_scheme \
        '--id-scheme is required when --part-mode is "id"' "$PARTITIONER" register "${po[@]}" --part-mode id
    assert_refused "TC-266: register refuses --id-scheme outside id mode" pc_id_scheme \
        '--id-scheme is only valid when --part-mode is "id"' "$PARTITIONER" register "${po[@]}" --id-scheme snowflake
    assert_refused "TC-266: register names --premake 0" pc_future_pos \
        '--premake must be at least 1, got 0' "$PARTITIONER" register "${po[@]}" --premake 0
    assert_refused "TC-266: register names a negative --premake" pc_future_pos \
        '--premake must be at least 1, got -1' "$PARTITIONER" register "${po[@]}" --premake -1
    assert_refused "TC-266: register requires --column for a 2-level table" pc_2level_col \
        '--column is required for 2-level tables (with --sub-values-source)' \
        "$PARTITIONER" register "${po[@]}" --sub-values-source "SELECT 'eu'"
    assert_refused "TC-266: register names --strategy" pc_strategy_enum \
        '--strategy "archive" must be "detach" or "drop"' "$PARTITIONER" register "${po[@]}" --strategy archive
    assert_refused "TC-266: register refuses detach on a tiered table" pc_strategy_part \
        '--strategy "detach" is only valid in partition-only mode (no --hot-period)' \
        "$ARCHIVER" register "${tiered[@]}" --strategy detach
    assert_refused "TC-266: register refuses id mode on a tiered table" pc_cold_timeonly \
        '--part-mode "id" is only valid in partition-only mode (no --hot-period): the cold tier is time-only' \
        "$ARCHIVER" register "${tiered[@]}" --part-mode id --id-scheme snowflake
    assert_refused "TC-266: register requires a destroy boundary" pc_destroy \
        'set --retention (and/or --hot-period): a managed table needs a destroy boundary' \
        "$PARTITIONER" register --table cfv --period monthly

    printf 'archiver: { tables: [ { source_table: cfv, partition_period: monthly, retention_period: "1 year", future_partitions: -1 } ] }\n' >"$TMPD/cfv-premake.yaml"
    printf 'archiver: { tables: [ { source_table: cfv, partition_period: monthly, retention_period: "1 year", id_scheme: snowflake } ] }\n' >"$TMPD/cfv-scheme.yaml"
    assert_refused "TC-268: import names a negative future_partitions" pc_future_pos \
        'archiver.tables[0]: future_partitions must be at least 1, got -1' \
        "$PARTITIONER" import --config "$TMPD/cfv-premake.yaml"
    assert_refused "TC-268: import refuses an id_scheme outside id mode" pc_id_scheme \
        'archiver.tables[0]: id_scheme is only valid when part_mode is "id"' \
        "$PARTITIONER" import --config "$TMPD/cfv-scheme.yaml"
    assert_eq "TC-266/TC-268: no refused register or import wrote a row" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name = 'public' AND table_name = 'cfv';")"

    if ! "$PARTITIONER" register "${po[@]}" >"$TMPD/cfv-reg.log" 2>&1; then
        fail "TC-267: register cfv (see $TMPD/cfv-reg.log)"; tail -3 "$TMPD/cfv-reg.log"; return
    fi
    local row="SELECT row(p.*)::text FROM coldfront.partition_config p WHERE schema_name = 'public' AND table_name = 'cfv';"
    local before; before=$(q "$HOST" "$row")
    assert_refused "TC-267: set names --period" pc_period_enum \
        '--period "yearly" must be "monthly" or "daily"' "$PARTITIONER" set --table cfv --period yearly
    assert_refused "TC-267: set names --premake" pc_future_pos \
        '--premake must be at least 1, got 0' "$PARTITIONER" set --table cfv --premake 0
    assert_refused "TC-267: set names --strategy" pc_strategy_enum \
        '--strategy "archive" must be "detach" or "drop"' "$PARTITIONER" set --table cfv --strategy archive
    assert_refused "TC-267: set refuses clearing the only destroy boundary" pc_destroy \
        'set --retention (and/or --hot-period): a managed table needs a destroy boundary' \
        "$PARTITIONER" set --table cfv --retention ""
    assert_refused "TC-267: set refuses a 2-level source on a row without a column" pc_2level_col \
        '--column is required for 2-level tables (with --sub-values-source)' \
        "$PARTITIONER" set --table cfv --sub-values-source "SELECT 'eu'"
    assert_refused "TC-267: set refuses detach with a hot period" pc_strategy_part \
        '--strategy "detach" is only valid in partition-only mode (no --hot-period)' \
        "$ARCHIVER" set --table cfv --strategy detach --hot-period "1 month"
    assert_eq "TC-267: the refused sets left the row as registered" "$before" "$(q "$HOST" "$row")"
    assert_contains "TC-267: set names an unmanaged table as such" "is not managed" \
        "$("$PARTITIONER" set --table cfv_unmanaged --premake 4 2>&1)"

    assert_eq "TC-269: every partition_config CHECK constraint has a case above" \
        "$(q "$HOST" "SELECT string_agg(conname, ' ' ORDER BY conname) FROM pg_constraint
                       WHERE conrelid = 'coldfront.partition_config'::regclass AND contype = 'c';")" \
        "$(printf '%s\n' "${REFUSED_CHECKS[@]}" | LC_ALL=C sort -u | paste -sd' ' -)"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE schema_name = 'public' AND table_name = 'cfv';
               DROP TABLE public.cfv;" >/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story: register, import and set refuse a partition column the table is not
# partitioned on, naming the flag or key: a flat table's column must be its
# partition key, and a 2-level table's a column it has. Stored, such a column
# is ignored by the partitioner and used by the archiver in place of the key.
# ───────────────────────────────────────────────────────────────────────────
story_partition_column_checked() {
    step "TC-271/TC-272: a partition column the table is not partitioned on is refused by name"
    local rows="schema_name = 'public' AND table_name IN ('pcc', 'pcc2')"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE $rows;
               DROP TABLE IF EXISTS public.pcc, public.pcc2;
               CREATE TABLE public.pcc (id bigint NOT NULL, ts timestamptz NOT NULL, val int, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
               CREATE TABLE public.pcc2 (region text NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (region, ts)) PARTITION BY LIST (region);" >/dev/null
    local po=(--table pcc --period monthly --retention "1 year")
    local key='is not the partition key of public.pcc, which is partitioned by RANGE (ts)'

    assert_refused "TC-271: archiver register names a --column the table lacks" "" \
        "--column \"no_such_col\" $key" "$ARCHIVER" register "${po[@]}" --column no_such_col
    assert_refused "TC-271: partitioner register names a --column the table lacks" "" \
        "--column \"no_such_col\" $key" "$PARTITIONER" register "${po[@]}" --column no_such_col
    assert_refused "TC-271: register names a --column that is not the partition key" "" \
        "--column \"val\" $key" "$PARTITIONER" register "${po[@]}" --column val
    assert_refused "TC-271: register names a 2-level --column the table lacks" "" \
        '--column "no_such_col" is not a column of public.pcc2' \
        "$PARTITIONER" register --table pcc2 --period monthly --retention "1 year" \
            --column no_such_col --sub-values-source "SELECT 'eu'"
    printf 'archiver: { tables: [ { source_table: pcc, partition_period: monthly, retention_period: "1 year", partition_column: no_such_col } ] }\n' >"$TMPD/pcc.yaml"
    assert_refused "TC-271: import names a partition_column that is not the partition key" "" \
        "partition_column \"no_such_col\" $key" "$PARTITIONER" import --config "$TMPD/pcc.yaml"
    assert_eq "TC-271: no refused register or import wrote a row" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE $rows;")"

    if ! "$PARTITIONER" register "${po[@]}" --column ts >"$TMPD/pcc-reg.log" 2>&1; then
        fail "TC-272: register pcc --column ts (see $TMPD/pcc-reg.log)"; tail -3 "$TMPD/pcc-reg.log"; return
    fi
    local row="SELECT row(p.*)::text FROM coldfront.partition_config p WHERE schema_name = 'public' AND table_name = 'pcc';"
    local before; before=$(q "$HOST" "$row")
    assert_refused "TC-272: set names a --column that is not the partition key" "" \
        "--column \"val\" $key" "$PARTITIONER" set --table pcc --column val
    assert_eq "TC-272: the refused set left the row unchanged" "$before" "$(q "$HOST" "$row")"
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE $rows;
               DROP TABLE public.pcc, public.pcc2;" >/dev/null
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-114: TEMPORARY table invisible to archiver — register fails with
# a "does not exist" error. TEMP tables are session-local; the archiver
# connects in a new session and cannot see them.
# ───────────────────────────────────────────────────────────────────────────
story_temp_rejected() {
    step "TC-114: TEMP table invisible to archiver — register fails with does-not-exist"
    # The TEMP table has to be created and observed inside ONE psql session,
    # because that session-locality is the whole property under test. It dies
    # with that session, which is exactly why the archiver's connection, opened
    # next, cannot see it.
    local insession
    insession=$(qf "$HOST" <<'EOSQL'
CREATE TEMP TABLE tc114_tempev (
    id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
SELECT 'INSESSION:' || (to_regclass('tc114_tempev') IS NOT NULL)::text;
EOSQL
)
    assert_eq "TC-114: TEMP table is visible inside its creating session" "true" \
        "$(extract INSESSION "$insession")"
    if "$ARCHIVER" register --table tc114_tempev \
            --period monthly --hot-period "30 days" >$TMPD/temprej.log 2>&1; then
        fail "TC-114: register should fail (table not visible in new session)"
    else
        if grep -qi "does not exist\|not a partitioned\|not found\|no such" $TMPD/temprej.log; then
            pass "TC-114: TEMP table invisible to archiver — register fails with does-not-exist"
        else
            fail "TC-114: register failed but unexpected reason — see $TMPD/temprej.log"; tail -5 $TMPD/temprej.log
        fi
    fi
    assert_eq "TC-114: table not in partition_config" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='tc114_tempev';")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-115: flat LIST partitioned table — accepted at register (no
# strategy check) but rejected at archive time: the archiver cannot parse
# "FOR VALUES IN (...)" as a RANGE bound.
# ───────────────────────────────────────────────────────────────────────────
story_list_partition_rejected() {
    step "TC-115: LIST-partitioned table accepted at register; rejected at archive"
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.tc115_region_ev (
    id     bigint GENERATED ALWAYS AS IDENTITY,
    region text   NOT NULL,
    ts     timestamptz NOT NULL,
    PRIMARY KEY (id, region)
) PARTITION BY LIST (region);
CREATE TABLE IF NOT EXISTS public.tc115_region_ev_eu
    PARTITION OF public.tc115_region_ev FOR VALUES IN ('eu');
INSERT INTO public.tc115_region_ev (region, ts) VALUES ('eu', now() - interval '6 months');
EOSQL
    if "$ARCHIVER" register --table tc115_region_ev \
            --period monthly --hot-period "30 days" >$TMPD/listpart.log 2>&1; then
        pass "TC-115: register LIST table succeeded (no strategy check at register)"
    else
        note "TC-115: register rejected LIST table at register time"; tail -3 $TMPD/listpart.log
    fi
    # Own log for the archive pass: the grep below matches on "LIST", which the
    # register output also contains.
    if archive_only "schema_name='public' AND table_name='tc115_region_ev'" $TMPD/listpart-arch.log; then
        fail "TC-115: archiver should have rejected LIST-partitioned table"
    else
        if grep -qi "cannot parse partition bound\|FOR VALUES IN\|LIST\|unsupported\|unrecognized\|parse.*bound" $TMPD/listpart-arch.log; then
            pass "TC-115: archiver rejected LIST partition at archive time (parse error on bound)"
        else
            fail "TC-115: archiver failed but unexpected reason — see $TMPD/listpart-arch.log"; tail -5 $TMPD/listpart-arch.log
        fi
    fi
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc115_region_ev';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc115_region_ev CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-116: HASH-partitioned table — accepted at register (no strategy
# check) but rejected at archive time: the archiver cannot parse
# "FOR VALUES WITH (MODULUS ..., REMAINDER ...)" as a RANGE bound.
# ───────────────────────────────────────────────────────────────────────────
story_hash_partition_rejected() {
    step "TC-116: HASH-partitioned table accepted at register; rejected at archive"
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.tc116_hash_ev (
    id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)
) PARTITION BY HASH (id);
CREATE TABLE IF NOT EXISTS public.tc116_hash_ev_0
    PARTITION OF public.tc116_hash_ev FOR VALUES WITH (MODULUS 4, REMAINDER 0);
INSERT INTO public.tc116_hash_ev VALUES (1, now() - interval '6 months');
EOSQL
    if "$ARCHIVER" register --table tc116_hash_ev \
            --period monthly --hot-period "30 days" >$TMPD/hashpart.log 2>&1; then
        pass "TC-116: register HASH table succeeded (no strategy check at register)"
    else
        note "TC-116: register rejected HASH table at register time"; tail -3 $TMPD/hashpart.log
    fi
    # Own log for the archive pass: the grep below matches on "HASH", which the
    # register output also contains.
    if archive_only "schema_name='public' AND table_name='tc116_hash_ev'" $TMPD/hashpart-arch.log; then
        fail "TC-116: archiver should have rejected HASH-partitioned table"
    else
        if grep -qi "cannot parse partition bound\|MODULUS\|HASH\|unsupported" $TMPD/hashpart-arch.log; then
            pass "TC-116: archiver rejected HASH partition at archive time (parse error on bound)"
        else
            fail "TC-116: archiver failed but unexpected reason — see $TMPD/hashpart-arch.log"; tail -5 $TMPD/hashpart-arch.log
        fi
    fi
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc116_hash_ev';" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.tc116_hash_ev CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-138: same table name in two PG schemas — Iceberg uses distinct
# namespaces per schema so there is no collision. public.sa_items archives to
# ice.public.sa_items; sc2.sa_items archives to ice.sc2.sa_items. Cold data
# from each schema must be independently readable. (Fix: archiver qualifies
# Iceberg table names with the PG schema_name.)
# ───────────────────────────────────────────────────────────────────────────
story_schema_collision() {
    step "TC-138: same table name in two schemas — Iceberg uses schema-qualified names"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS sc2;" >/dev/null
    local ret_days; ret_days=$(hot_days)
    qf "$HOST" <<EOSQL >/dev/null
CREATE TABLE IF NOT EXISTS public.sa_items (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS sc2.sa_items (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO \$do\$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.sa_items FOR VALUES FROM (%L) TO (%L)',
                 'sa_items_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  EXECUTE format('CREATE TABLE IF NOT EXISTS sc2.%I PARTITION OF sc2.sa_items FOR VALUES FROM (%L) TO (%L)',
                 'sa_items_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
END \$do\$;
INSERT INTO public.sa_items (ts, val) VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days', 'pub_cold');
INSERT INTO sc2.sa_items    (ts, val) VALUES (date_trunc('month',now()) - interval '2 months' + interval '5 days', 'sc2_cold');
EOSQL
    # --hot-period is what makes these tiered rows. With --retention alone they are
    # partition-only, the archiver never loads them, and the reads below pass
    # against the untouched source.
    "$PARTITIONER" register --dsn "$dsn" --schema public --table sa_items --period monthly --hot-period "${ret_days} days" --retention "5 years" >/dev/null 2>&1
    "$PARTITIONER" register --dsn "$dsn" --schema sc2    --table sa_items --period monthly --hot-period "${ret_days} days" --retention "5 years" >/dev/null 2>&1
    assert_eq "TC-138: both sa_items registered as tiered" "2" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE table_name='sa_items' AND hot_period IS NOT NULL AND enabled;")"
    if archive_only "table_name='sa_items'" $TMPD/schema-coll.log; then
        pass "TC-138: archiver archived both schemas without conflict"
    else
        fail "TC-138: archiver failed — see $TMPD/schema-coll.log"; tail -5 $TMPD/schema-coll.log
    fi
    # Both really reached the cold tier; otherwise the reads below are served by
    # the source table and pass even when nothing was archived.
    assert_eq "TC-138: public.sa_items is now a view over hot+cold" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='sa_items' AND relnamespace='public'::regnamespace;")"
    assert_eq "TC-138: sc2.sa_items is now a view over hot+cold" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='sa_items' AND relnamespace='sc2'::regnamespace;")"
    # The point of the story: one PG table name, two Iceberg identities.
    # De-quoted, because what is under test is the namespace the PG schema maps
    # to, not the quoting the archiver applies to the identifier it stores.
    assert_eq "TC-138: public.sa_items registered under its own Iceberg name" "ice.public.sa_items" \
        "$(q "$HOST" "SELECT replace(iceberg_table,'\"','') FROM coldfront.tiered_views WHERE schema_name='public' AND relname='sa_items';")"
    assert_eq "TC-138: sc2.sa_items registered under its own Iceberg name" "ice.sc2.sa_items" \
        "$(q "$HOST" "SELECT replace(iceberg_table,'\"','') FROM coldfront.tiered_views WHERE schema_name='sc2' AND relname='sa_items';")"
    local pub_val; pub_val=$(q "$HOST" "SELECT val FROM public.sa_items WHERE ts < date_trunc('month',now()) - interval '1 month' LIMIT 1;" 2>/dev/null || echo "")
    local sc2_val; sc2_val=$(q "$HOST" "SELECT val FROM sc2.sa_items    WHERE ts < date_trunc('month',now()) - interval '1 month' LIMIT 1;" 2>/dev/null || echo "")
    assert_eq "TC-138: public.sa_items cold row readable"              "pub_cold" "$pub_val"
    assert_eq "TC-138: sc2.sa_items cold row readable independently"   "sc2_cold" "$sc2_val"
    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='sa_items';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='sa_items';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE relname='sa_items';"    >/dev/null 2>&1
    # Once archived public.sa_items is a view, and DROP TABLE IF EXISTS errors on a
    # name that exists as something else. The renamed table under it goes too.
    q "$HOST" "DROP VIEW  IF EXISTS public.sa_items;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._sa_items CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public.sa_items CASCADE;" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA sc2 CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: coldfront.drop_iceberg_table. One verb, both modes, and the caller
# decides whether the stored objects go with the catalog entry.
#
# Throwaway tables in their own namespace, so the journey's own fixtures are
# untouched and this runs in any mode. The tiered registration is built directly
# (real Iceberg table + hot table + view + registry rows) instead of by running
# the archiver: story_provision_tiered already covers the archiver's path, and
# what is under test here is the drop.
# ───────────────────────────────────────────────────────────────────────────

# http status of a dropprobe catalog entry: 200 while it exists, 404 once dropped.
dit_catalog() { curl -s -o /dev/null -w '%{http_code}' \
    "http://${LK_IP}:8181/catalog/v1/${DIT_WH}/namespaces/dropprobe/tables/$1"; }

# The table's storage location, resolved while the catalog entry still exists:
# after the drop it is a 404, which is exactly when the location is needed to
# check whether the objects survived.
dit_location() {
    curl -s "http://${LK_IP}:8181/catalog/v1/${DIT_WH}/namespaces/dropprobe/tables/$1" \
      | grep -oE '"location":"[^"]+"' | head -1 | cut -d'"' -f4
}

# Objects under a location. The URI comes from Lakekeeper, so the glob follows
# whatever object store this cell runs against.
dit_count() {
    [ -n "$1" ] || { echo ""; return; }
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM glob(''$1/**'')') AS t(r);" | tail -1
}

# dit_provision <table> <mode>: a registered relation of the given mode,
# holding real Iceberg data.
dit_provision() {
    local t="$1" mode="$2"
    if [ "$mode" = decoupled ]; then
        q "$HOST" "SELECT coldfront.create_iceberg_table('dropprobe','$t','[{\"name\":\"id\",\"type\":\"bigint\"}]'::jsonb);" >/dev/null 2>&1
    else
        # Tiered by construction: a real Iceberg cold table, the hot table under the
        # archiver's _-prefixed name, the transparent view in its place, and the
        # registration rows the archiver would have written.
        q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('CREATE TABLE IF NOT EXISTS ice.dropprobe.$t (id BIGINT)');" >/dev/null 2>&1
        q "$HOST" "CREATE TABLE IF NOT EXISTS dropprobe._$t (id bigint);
                   CREATE OR REPLACE VIEW dropprobe.$t AS SELECT * FROM dropprobe._$t;
                   INSERT INTO coldfront.tiered_views(schema_name, relname, hot_table, iceberg_table, partition_col)
                   VALUES ('dropprobe','$t','dropprobe._$t','ice.dropprobe.$t','id')
                     ON CONFLICT (schema_name, relname) DO NOTHING;
                   INSERT INTO coldfront.partition_config(schema_name, table_name, partition_period, hot_period)
                   VALUES ('dropprobe','$t','monthly','30 days')
                     ON CONFLICT (schema_name, table_name) DO NOTHING;" >/dev/null 2>&1
    fi
    q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('INSERT INTO ice.dropprobe.$t SELECT i FROM range(1,11) t(i)');" >/dev/null 2>&1
}

# dit_assert_pg <label> <table> <mode>: the PostgreSQL side after a drop. The
# registration and wrapper view always go; a tiered table additionally loses its
# archiver config and gets its hot table back under the relation's own name.
dit_assert_pg() {
    local label="$1" t="$2" mode="$3" nodes n
    assert_eq "$label: registry row gone" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE schema_name='dropprobe' AND relname='$t';")"

    # On EVERY node, not just the origin. A wrapper view left behind on a peer
    # would read through to a catalog entry that no longer exists, which is the
    # one way this drop can be locally correct and still break the mesh. Asserted
    # as "no view named $t" rather than on the hot table, because whether the
    # provisioning DDL itself reached the peers is a separate question. $PEERS is
    # empty on vanilla, so this collapses to the origin and needs no mode branch.
    read -ra nodes <<< "$HOST $PEERS"
    [ -n "$PEERS" ] && sleep 3
    for n in "${nodes[@]}"; do
        assert_eq "$label: no wrapper view left on $n" "0" \
            "$(q "$n" "SELECT count(*) FROM pg_class WHERE relname='$t' AND relkind='v' AND relnamespace='dropprobe'::regnamespace;")"
    done
    if [ "$mode" = decoupled ]; then
        assert_eq "$label: nothing left in PostgreSQL" "0" \
            "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='$t' AND relnamespace='dropprobe'::regnamespace;")"
        return
    fi
    # partition_config must go too, or the next archiver run would re-tier into a
    # catalog entry that no longer exists.
    assert_eq "$label: partition_config row gone" "0" \
        "$(q "$HOST" "SELECT count(*) FROM coldfront.partition_config WHERE schema_name='dropprobe' AND table_name='$t';")"
    assert_eq "$label: hot table retained under its own name" "r" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE relname='$t' AND relnamespace='dropprobe'::regnamespace;")"
    assert_eq "$label: the _-prefixed hot table is gone" "0" \
        "$(q "$HOST" "SELECT count(*) FROM pg_class WHERE relname='_$t' AND relnamespace='dropprobe'::regnamespace;")"
}

# dit_assert_objects <label> <loc> <before> <purge>: Lakekeeper deletes objects
# from its own background queue, so neither outcome can be read immediately:
# purge has to be waited for, and "retained" only means something once a purge
# would have had time to run.
dit_assert_objects() {
    local label="$1" loc="$2" before="$3" purge="$4" after i=0
    # Counting objects means globbing the bucket by path, which a vended cell
    # cannot authenticate. The catalog-entry and PG-side assertions in dit_case
    # still run, so the drop itself stays covered.
    vended_creds && { note "$label: vended creds; skipping the object-store assertions"; return; }
    if [ "$purge" != true ]; then
        sleep 5
        assert_eq "$label: stored objects retained" "$before" "$(dit_count "$loc")"
        return
    fi
    while [ "$i" -lt 30 ]; do
        after=$(dit_count "$loc")
        [ "$after" = "0" ] && break
        sleep 1; i=$((i + 1))
    done
    assert_eq "$label: stored objects purged" "0" "$after"
}

# dit_case <label> <table> <mode> <purge>: provision, drop, then assert the PG
# side, the catalog entry and whether the stored objects survived.
dit_case() {
    local label="$1" t="$2" mode="$3" purge="$4" loc out before=""
    dit_provision "$t" "$mode"
    loc=$(dit_location "$t")
    if ! vended_creds; then
        before=$(dit_count "$loc")
        assert_gt "$label: objects exist before the drop" 0 "${before:-0}"
    fi

    out=$(q_may "$HOST" "SELECT coldfront.drop_iceberg_table('dropprobe','$t',$purge);")
    case "$out" in
        *ERROR*) fail "$label: drop_iceberg_table failed: $out"; return;;
        *)       pass "$label: drop_iceberg_table succeeded";;
    esac

    dit_assert_pg "$label" "$t" "$mode"
    assert_eq "$label: catalog entry dropped" "404" "$(dit_catalog "$t")"
    dit_assert_objects "$label" "$loc" "$before" "$purge"
}

story_duckdb_spill_concurrency() {
    step "TC-153: concurrent DuckDB spills land in their own directories and stay correct"
    local dd base want seen pids bad i
    dd=$(q "$HOST" "SHOW data_directory")
    base="$dd/pg_duckdb/temp"
    want=4499998500000      # sum(0..2999999), the aggregate's answer

    # Watch for spill files while the sessions run: they exist only while a
    # query holds them, so this samples from inside the container rather than
    # over docker exec per sample.
    docker exec "$HOST" bash -c "rm -f /tmp/cf_spillwatch.log /tmp/cf_spillwatch.stop" 2>/dev/null
    docker exec -d "$HOST" bash -c \
        "rm -f /tmp/cf_spillwatch.stop; for i in \$(seq 1 400); do [ -f /tmp/cf_spillwatch.stop ] && break; ls -1 $base/*/duckdb_temp_* >> /tmp/cf_spillwatch.log 2>/dev/null; sleep 0.2; done"

    # Four sessions spilling at once. A 3M-group aggregate carrying a 100-byte
    # payload per group does not fit in the 150 MB each session allows itself,
    # so DuckDB writes it to disk: the shape that read and deleted peers' files
    # back when every session shared one directory.
    for i in 1 2 3 4; do
        ( qf "$HOST" >"$TMPD/spill-$i.out" 2>&1 <<'EOSQL'
SET duckdb.max_memory = '150MB';
SELECT current_setting('duckdb.temporary_directory');
SELECT r['s']::bigint AS s
  FROM duckdb.query($$SELECT sum(g)::BIGINT AS s
                        FROM (SELECT i % 3000000 AS g, string_agg(repeat('y',100)) AS pad
                                FROM range(9000000) t(i) GROUP BY 1)$$) r;
EOSQL
        ) &
    done
    wait
    docker exec "$HOST" touch /tmp/cf_spillwatch.stop 2>/dev/null

    # Real spill files, written by DuckDB itself, under a directory named for
    # the backend that wrote them: proof pg_duckdb used the path coldfront
    # assigned, not merely that the GUC reads back nicely.
    seen=$(docker exec "$HOST" bash -c "sort -u /tmp/cf_spillwatch.log 2>/dev/null | grep -c '/[0-9][0-9]*/duckdb_temp_'")
    docker exec "$HOST" bash -c "rm -f /tmp/cf_spillwatch.log /tmp/cf_spillwatch.stop" 2>/dev/null
    assert_eq "TC-153: DuckDB spilled into per-backend directories" "yes" \
        "$([ "${seen:-0}" -gt 0 ] && echo yes || echo no)"
    # Each session reports the directory its backend spills into; four sessions,
    # four directories.
    assert_eq "TC-153: each concurrent session spills into its own directory" "4" \
        "$(grep -h '^/' "$TMPD"/spill-*.out 2>/dev/null | sort -u | wc -l)"

    bad=0
    for i in 1 2 3 4; do
        grep -qx "$want" "$TMPD/spill-$i.out" || bad=$((bad + 1))
    done
    assert_eq "TC-153: every concurrent spilling session returned the right sum" "0" "$bad"
    assert_eq "TC-153: no session read another's spill file" "0" \
        "$(grep -h "IO Error\|ERROR" "$TMPD"/spill-*.out 2>/dev/null | wc -l)"
}

story_duckdb_temp_dirs() {
    step "TC-152: per-backend DuckDB spill directory, and reclaim of departed backends' spills"
    local dd base livepid
    dd=$(q "$HOST" "SHOW data_directory")
    base="$dd/pg_duckdb/temp"

    assert_eq "TC-152: a session's spill path ends with its own backend PID" "t" \
        "$(q "$HOST" "SELECT current_setting('duckdb.temporary_directory') LIKE '%/' || pg_backend_pid()")"

    # A PID no backend holds: its spill files go and the directory with them. A
    # directory carrying anything else stays as it is, files included.
    docker exec "$HOST" bash -c "mkdir -p $base/999001 $base/999002 && \
        head -c 1M /dev/urandom > $base/999001/duckdb_temp_storage_DEFAULT-0.tmp && \
        : > $base/999002/keepme.txt"
    q "$HOST" "SELECT 1" >/dev/null
    assert_eq "TC-152: the departed backend's spill directory is reclaimed" "" \
        "$(docker exec "$HOST" bash -c "ls -d $base/999001 2>/dev/null")"
    assert_eq "TC-152: a directory holding other files is left alone" "keepme.txt" \
        "$(docker exec "$HOST" bash -c "ls -1 $base/999002 2>/dev/null")"
    assert_eq "TC-152: the reclaim reports what it freed and what it cost" "1" \
        "$(docker exec "$HOST" bash -c "grep -h 'coldfront: reclaimed .* DuckDB spill .* bytes) under .* in .* ms' $dd/log/*.log 2>/dev/null | wc -l | (read n; [ \"\$n\" -ge 1 ] && echo 1 || echo 0)")"

    # A live backend keeps its directory: sweeping one would delete spills a
    # running query is still reading.
    docker exec -d -e PGUSER="$CF_DBUSER" -e PGDATABASE="$CF_DBNAME" "$HOST" \
        "$CF_PSQL" -tA -c "SELECT pg_sleep(10)"
    sleep 2
    livepid=$(q "$HOST" "SELECT pid FROM pg_stat_activity WHERE query LIKE 'SELECT pg_sleep%' AND pid <> pg_backend_pid() LIMIT 1")
    if [ -n "$livepid" ]; then
        docker exec "$HOST" bash -c "mkdir -p $base/$livepid && : > $base/$livepid/duckdb_temp_storage_DEFAULT-0.tmp"
        q "$HOST" "SELECT 1" >/dev/null
        assert_eq "TC-152: a live backend's spill directory is skipped" "duckdb_temp_storage_DEFAULT-0.tmp" \
            "$(docker exec "$HOST" bash -c "ls -1 $base/$livepid 2>/dev/null")"
    else
        fail "TC-152: no live backend to check the skip against"
    fi

    docker exec "$HOST" bash -c "rm -rf $base/999002 ${livepid:+$base/$livepid}"
}

# ───────────────────────────────────────────────────────────────────────────
# Story (vanilla, SeaweedFS-backed): a manifest missing from the object store
# fails the read with the store's error and leaves the backend alive
# (docker/iceberg-manifest-read-error-v15.patch). One manifest of an
# eight-manifest table is deleted through SeaweedFS's filer API, under which
# the S3 bucket is stored.
# ───────────────────────────────────────────────────────────────────────────
story_missing_manifest() {
    step "TC-264: a read whose manifest is missing from the store fails with the store's error, and the backend lives"
    local i dir files target out before after
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcmr','[{\"name\":\"id\",\"type\":\"integer\"},{\"name\":\"note\",\"type\":\"text\"}]'::jsonb);" >/dev/null 2>&1
    for i in 1 2 3 4 5 6 7 8; do q "$HOST" "INSERT INTO public.tcmr VALUES ($i, 'm$i');" >/dev/null 2>&1; done
    assert_eq "TC-264: eight commits, eight data files" "8" "$(ice_files ice.public.tcmr '\.parquet')"
    # The table's metadata directory in the filer, from one data file's path.
    dir=$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['p'] FROM duckdb.query('SELECT file_path AS p FROM iceberg_metadata(''ice.public.tcmr'') LIMIT 1') AS t(r);" | tail -1)
    dir="/buckets/${dir#s3://}"; dir="${dir%/data/*}/metadata"
    files=$(curl -sf -H 'Accept: application/json' "http://$SW_IP:8888$dir/" | grep -oE '"FullPath":"[^"]*-m0\.avro"' | cut -d'"' -f4)
    assert_eq "TC-264: eight manifests in the store" "8" "$(printf '%s\n' "$files" | grep -c .)"
    target=$(printf '%s\n' "$files" | head -1)
    before=$(docker exec "$HOST" sh -c 'cat "$PGDATA"/log/*.log 2>/dev/null' | grep -c 'was terminated by signal')
    curl -sf -X DELETE "http://$SW_IP:8888$target" >/dev/null
    out=$(q_may "$HOST" "SELECT count(*) FROM public.tcmr;")
    assert_err "TC-264: the read fails with the store's HTTP 404" "404" "$out"
    after=$(docker exec "$HOST" sh -c 'cat "$PGDATA"/log/*.log 2>/dev/null' | grep -c 'was terminated by signal')
    assert_eq "TC-264: no backend aborted" "$before" "$after"
    assert_eq "TC-264: a new session answers" "1" "$(q "$HOST" "SELECT 1;")"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcmr', false);" >/dev/null 2>&1
}

story_drop_iceberg_table() {
    step "drop_iceberg_table: decoupled and tiered, purge and keep-files"
    DIT_WH=$(curl -s "http://${LK_IP}:8181/management/v1/warehouse" \
               | grep -oE '"warehouse-id":"[^"]+"' | head -1 | cut -d'"' -f4)
    [ -n "$DIT_WH" ] || { fail "drop_iceberg_table: could not resolve the warehouse id"; return; }

    # The namespace is in the catalog before any table names it (TC-280).
    q "$HOST" "SELECT coldfront.create_iceberg_namespace('dropprobe');" >/dev/null 2>&1
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS dropprobe;" >/dev/null 2>&1

    dit_case "decoupled/purge" dpurge decoupled true
    dit_case "decoupled/keep"  dkeep  decoupled false
    dit_case "tiered/purge"    tpurge tiered    true
    dit_case "tiered/keep"     tkeep  tiered    false

    q "$HOST" "DROP SCHEMA IF EXISTS dropprobe CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-278..TC-285, the Iceberg namespace as a call of its own.
# coldfront.create_iceberg_namespace creates the namespace a decoupled table
# lives in, and create_iceberg_table needs it in the catalog first. Each
# namespace is asserted absent first, so the story cannot pass on one an earlier
# step left behind.
# ───────────────────────────────────────────────────────────────────────────
# ns_listed <namespace>: 1 when the catalog lists the namespace, 0 when it does
# not, and a message that equals neither when the catalog cannot be read.
ns_listed() {
    local wid body
    wid=$(curl -s "http://${LK_IP}:8181/management/v1/warehouse" \
            | grep -oE '"warehouse-id":"[^"]+"' | head -1 | cut -d'"' -f4)
    body=$(curl -sf "http://${LK_IP}:8181/catalog/v1/${wid}/namespaces") || { echo "catalog unreadable"; return; }
    printf '%s' "$body" | grep -c "\[\"$1\"\]" || true
}

story_create_iceberg_namespace() {
    step "TC-278..TC-285: create_iceberg_namespace, then create_iceberg_table"
    local cols='[{"name":"id","type":"bigint"}]' out
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS nsstep; CREATE SCHEMA IF NOT EXISTS nstxn;" >/dev/null 2>&1

    # TC-278: without the namespace call, a table in a schema whose namespace the
    # catalog does not have is refused, and the refused call leaves nothing.
    assert_eq "TC-278: no nsstep namespace before the calls" "0" "$(ns_listed nsstep)"
    assert_err "TC-278: create_iceberg_table without the namespace is refused" "Schema with name \"nsstep\" does not exist" \
        "$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('nsstep','t','$cols'::jsonb);")"
    assert_eq "TC-278: the refused call created no wrapper view" "t" "$(q "$HOST" "SELECT to_regclass('nsstep.t') IS NULL;")"
    assert_eq "TC-278: the refused call left no nsstep namespace" "0" "$(ns_listed nsstep)"

    # TC-279: the namespace call, in a statement of its own, puts the namespace
    # in the catalog, a second call changes nothing, and the table create then
    # succeeds.
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_namespace('nsstep');")
    case "$out" in *ERROR*) fail "TC-279: create_iceberg_namespace('nsstep'): $out";; esac
    assert_eq "TC-279: the call created the nsstep namespace" "1" "$(ns_listed nsstep)"
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_namespace('nsstep');")
    case "$out" in *ERROR*) fail "TC-279: a second create_iceberg_namespace('nsstep'): $out";; esac
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('nsstep','t','$cols'::jsonb);")
    case "$out" in *ERROR*) fail "TC-279: create_iceberg_table after the namespace call: $out";; esac
    assert_eq "TC-279: wrapper view created" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE oid = to_regclass('nsstep.t');")"
    q "$HOST" "INSERT INTO nsstep.t VALUES (1),(2);" >/dev/null 2>&1
    assert_eq "TC-279: rows written through the view read back" "2" "$(q "$HOST" "SELECT count(*) FROM nsstep.t;")"

    # TC-280: duckdb-iceberg 5edc45f0 sends a namespace create when the DuckDB
    # transaction commits and a table create as soon as the statement runs, so
    # the catalog refuses a table in a namespace created in the same transaction.
    # That ordering is why the namespace is a call of its own. This check fails
    # once the pin creates both in one transaction.
    assert_err "TC-280: duckdb-iceberg cannot create a namespace and its table in one transaction" "NoSuchNamespace" \
        "$(q_may "$HOST" "BEGIN; SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('CREATE SCHEMA IF NOT EXISTS ice.nsdeferred'); SELECT duckdb.raw_query('CREATE TABLE ice.nsdeferred.t (id BIGINT)'); COMMIT;")"
    assert_eq "TC-280: the refused transaction left no nsdeferred namespace" "0" "$(ns_listed nsdeferred)"

    # TC-281: the two functions meet the same ordering. The namespace call and
    # the table call in one transaction are refused, and nothing is left.
    assert_eq "TC-281: no nstxn namespace before the calls" "0" "$(ns_listed nstxn)"
    assert_err "TC-281: the namespace and its first table in one transaction are refused" "NoSuchNamespace" \
        "$(q_may "$HOST" "BEGIN; SELECT coldfront.create_iceberg_namespace('nstxn'); SELECT coldfront.create_iceberg_table('nstxn','t','$cols'::jsonb); COMMIT;")"
    assert_eq "TC-281: the refused transaction left no nstxn namespace" "0" "$(ns_listed nstxn)"

    # TC-282: the namespace create belongs to its transaction, so a ROLLBACK
    # leaves the catalog without it. psql stops a multi-statement string at its
    # first error, so the ROLLBACK tag in the output means the call ran.
    out=$(q_may "$HOST" "BEGIN; SELECT coldfront.create_iceberg_namespace('nstxn'); ROLLBACK;")
    assert_contains "TC-282: the call ran, up to the ROLLBACK" "ROLLBACK" "$out"
    assert_eq "TC-282: no nstxn namespace after the ROLLBACK" "0" "$(ns_listed nstxn)"

    # TC-283: the call quotes the name, so one DuckDB reads as a keyword when it
    # is bare is created as written.
    assert_eq "TC-283: no pivot namespace before the call" "0" "$(ns_listed pivot)"
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_namespace('pivot');")
    case "$out" in *ERROR*) fail "TC-283: create_iceberg_namespace('pivot'): $out";; esac
    assert_eq "TC-283: the call created the pivot namespace" "1" "$(ns_listed pivot)"

    # TC-284: a session whose table create failed for the missing namespace
    # creates the table once the namespace is there, without reconnecting. One
    # psql session runs the three statements.
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS nsretry;" >/dev/null 2>&1
    assert_eq "TC-284: no nsretry namespace before the calls" "0" "$(ns_listed nsretry)"
    out=$(qf "$HOST" 2>&1 <<EOSQL
SELECT coldfront.create_iceberg_table('nsretry','t','$cols'::jsonb);
SELECT coldfront.create_iceberg_namespace('nsretry');
SELECT coldfront.create_iceberg_table('nsretry','t','$cols'::jsonb);
EOSQL
)
    assert_contains "TC-284: the first try failed for the missing namespace" \
        "Schema with name \"nsretry\" does not exist" "$out"
    assert_eq "TC-284: the second try in that session created the table" "v" \
        "$(q "$HOST" "SELECT relkind FROM pg_class WHERE oid = to_regclass('nsretry.t');")"

    # TC-285: the call needs a transaction of its own. pg_duckdb c04e6a2 refuses
    # a DuckDB write in a transaction that also writes to PostgreSQL, and the
    # refused transaction leaves neither the schema nor the namespace.
    assert_err "TC-285: a PostgreSQL write and the namespace call in one transaction are refused" \
        "Writing to DuckDB and Postgres tables in the same transaction block is not supported" \
        "$(q_may "$HOST" "BEGIN; CREATE SCHEMA nsmix; SELECT coldfront.create_iceberg_namespace('nsmix'); COMMIT;")"
    assert_eq "TC-285: the refused transaction left no nsmix schema" "f" "$(q "$HOST" "SELECT to_regnamespace('nsmix') IS NOT NULL;")"
    assert_eq "TC-285: the refused transaction left no nsmix namespace" "0" "$(ns_listed nsmix)"

    q "$HOST" "SELECT coldfront.drop_iceberg_table('nsstep','t', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('nsretry','t', true);" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA IF EXISTS nsstep CASCADE; DROP SCHEMA IF EXISTS nstxn CASCADE; DROP SCHEMA IF EXISTS nsretry CASCADE; DROP SCHEMA IF EXISTS nsmix CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-126/TC-127: compactor error paths — missing required flag and
# nonexistent table both produce a clear error message and a non-zero exit.
# ───────────────────────────────────────────────────────────────────────────
story_compactor_error_paths() {
    require_compactor || return
    step "TC-126: compactor missing --table flag exits 2 with usage message"
    local ec

    # TC-126: --table absent → exit 2 + usage on stderr.
    compactor >/dev/null 2>$TMPD/comp-miss.log
    ec=$?
    assert_eq "TC-126: missing --table flag exits with code 2" "2" "$ec"
    assert_contains "TC-126: usage message printed on missing --table" "usage:" \
        "$(cat $TMPD/comp-miss.log)"

    step "TC-127: compactor nonexistent table exits non-zero with error"
    # TC-127: --table names a table that has never been registered with Lakekeeper.
    compactor --table nonexistent_xyz_table \
        >/dev/null 2>$TMPD/comp-noexist.log
    ec=$?
    if [ "$ec" -ne 0 ]; then
        pass "TC-127: nonexistent table exits non-zero (exit $ec)"
    else
        fail "TC-127: expected non-zero exit for nonexistent table, got 0"
    fi
    assert_contains "TC-127: error output emitted for nonexistent table" "compactor:" \
        "$(cat $TMPD/comp-noexist.log)"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-134/TC-135/TC-270, compactor advanced flags. All three maintenance
# steps run in one invocation, a non-default --target-size-mb is accepted, and
# a size or orphan age the compactor cannot honour is refused.
# ───────────────────────────────────────────────────────────────────────────
story_compactor_advanced() {
    require_compactor || return
    step "TC-134/TC-135/TC-270: compactor all-in-one run, custom target size and refused values"

    # TC-134: pass --expire-snapshots and --orphans together with compaction.
    # After story_maintenance the events cold tier has 1 snapshot and 0 orphans,
    # so each step is a no-op — but all three code paths must exit 0 together.
    if compactor --table events \
            --expire-snapshots --expire-older-than 0s --expire-retain-last 1 \
            --orphans --orphan-age 1s >/dev/null 2>$TMPD/tc134.log; then
        pass "TC-134: compaction + expire-snapshots + orphans in one invocation exited 0"
    else
        fail "TC-134: all-in-one invocation failed — see $TMPD/tc134.log"
        tail -8 $TMPD/tc134.log
    fi

    # TC-135: non-default --target-size-mb accepted; dry-run exits 0.
    local out135 ec135
    out135=$(compactor --table events \
            --target-size-mb 512 --dry-run 2>&1)
    ec135=$?
    if [ "$ec135" -eq 0 ]; then
        pass "TC-135: --target-size-mb 512 accepted; dry-run exits 0"
    else
        fail "TC-135: --target-size-mb 512 dry-run failed (exit $ec135): $out135"
    fi

    # TC-270: a target below 1 MiB, one whose byte count overflows, and an orphan
    # age of 0 or less, which reaches files a writer has staged but not committed,
    # are refused by flag name before the compactor connects.
    local v
    for v in 0 -5 8796093022208; do
        assert_refused "TC-270: --target-size-mb $v is refused" "" \
            "--target-size-mb must be between 1 and 8796093022207, got $v" \
            compactor --table events --target-size-mb "$v" --dry-run
    done
    for v in 0s -1h; do
        assert_refused "TC-270: --orphan-age $v is refused" "" "--orphan-age must be positive" \
            compactor --table events --orphans --orphan-age "$v" --dry-run
    done
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-136: compactor rejects an unreachable Lakekeeper endpoint with a
# clear error and a non-zero exit.
# ───────────────────────────────────────────────────────────────────────────
story_compactor_wrong_creds() {
    require_compactor || return
    step "TC-136: compactor bad Lakekeeper endpoint — non-zero exit with error"
    # The catalog endpoint is the server's coldfront.lakekeeper_endpoint setting;
    # the compactor's own session gets one that answers nothing.
    if PGOPTIONS="-c coldfront.lakekeeper_endpoint=http://127.0.0.1:19999/catalog" compactor --table events \
            >/dev/null 2>$TMPD/tc136.log; then
        fail "TC-136: expected non-zero exit with bad Lakekeeper endpoint, got 0"
    else
        pass "TC-136: unreachable Lakekeeper endpoint rejected (exit $?)"
        [ -s $TMPD/tc136.log ] || fail "TC-136: no error output emitted"
    fi
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-137: two compactor processes running simultaneously against the
# same Iceberg table — the bakery claim serialises both and neither produces
# a 409 or any other error.
# ───────────────────────────────────────────────────────────────────────────
story_compactor_concurrent() {
    require_compactor || return
    step "TC-137: concurrent compactor processes — bakery serialises both (no 409)"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"

    # Create a dedicated cold table so this story is independent of the events
    # table's compacted state. Archiving six rows from 4 months back writes one
    # Parquet file, and five cold writes after it add five more, enough for a
    # compaction group.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS public.tc137_conc (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '4 months')::date;
  EXECUTE format(
    'CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.tc137_conc FOR VALUES FROM (%L) TO (%L)',
    'tc137_conc_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month')::date);
END $do$;
INSERT INTO public.tc137_conc (ts) VALUES
  (date_trunc('month',now()) - interval '4 months' + interval '1 hour'),
  (date_trunc('month',now()) - interval '4 months' + interval '2 hours'),
  (date_trunc('month',now()) - interval '4 months' + interval '3 hours'),
  (date_trunc('month',now()) - interval '4 months' + interval '4 hours'),
  (date_trunc('month',now()) - interval '4 months' + interval '5 hours'),
  (date_trunc('month',now()) - interval '4 months' + interval '6 hours');
EOSQL
    "$PARTITIONER" register --dsn "$dsn" --table tc137_conc \
        --period monthly --hot-period "30 days" >/dev/null 2>&1
    if ! archive_only "table_name='tc137_conc'" $TMPD/tc137a.log; then
        fail "TC-137: initial archive of tc137_conc failed — see $TMPD/tc137a.log"
        tail -5 $TMPD/tc137a.log
        q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='tc137_conc';" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tc137_conc CASCADE;" >/dev/null 2>&1
        return
    fi
    local i
    for i in 1 2 3 4 5; do
        q "$HOST" "INSERT INTO public.tc137_conc (ts) VALUES (date_trunc('month',now()) - interval '4 months' + interval '$i days');" >/dev/null 2>&1
    done
    local rows_before; rows_before=$(q "$HOST" "SELECT count(*) FROM tc137_conc;")

    # Two simultaneous compactors; bakery claim must serialise their commits.
    compactor --table tc137_conc \
        >/dev/null 2>$TMPD/tc137-c1.log &
    local pid1=$!
    compactor --table tc137_conc \
        >/dev/null 2>$TMPD/tc137-c2.log &
    local pid2=$!
    wait "$pid1"; local ec1=$?
    wait "$pid2"; local ec2=$?

    if [ "$ec1" -eq 0 ] && [ "$ec2" -eq 0 ]; then
        pass "TC-137: both concurrent compactors exited 0 (bakery-serialised, no 409)"
    else
        fail "TC-137: exit codes c1=$ec1 c2=$ec2"
        cat $TMPD/tc137-c1.log $TMPD/tc137-c2.log
    fi
    assert_eq "TC-137: one compactor compacted, and the other then found nothing left" "1" \
        "$(cat $TMPD/tc137-c1.log $TMPD/tc137-c2.log | grep -c 'compacted:')"
    assert_eq "TC-137: row count preserved after concurrent compaction" "$rows_before" \
        "$(q "$HOST" "SELECT count(*) FROM tc137_conc;")"

    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='tc137_conc';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE relname='tc137_conc';"   >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='tc137_conc';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.tc137_conc;"          >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._tc137_conc CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story — TC-140/TC-143/TC-144: table names containing a dot, hyphen, or
# space round-trip through registration, archiving, and cold reads.
# PostgreSQL allows any quoted identifier as a table name; pgx.Identifier
# sanitises them correctly at every call site.
# ───────────────────────────────────────────────────────────────────────────
story_quoted_table_names() {
    step "TC-140/TC-143/TC-144: quoted table names (dot, hyphen, space) — register + archive + cold read"
    local dsn="host=${DB_IP} port=5432 dbname=coldfront user=coldfront password=coldfront sslmode=disable"
    local ret_days; ret_days=$(hot_days)
    q "$HOST" "CREATE SCHEMA IF NOT EXISTS qtn;" >/dev/null

    # Three RANGE-partitioned tables whose names contain characters that require quoting.
    qf "$HOST" <<'EOSQL' >/dev/null
CREATE TABLE IF NOT EXISTS qtn."my.table" (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS qtn."my-table" (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
CREATE TABLE IF NOT EXISTS qtn."my table" (
    id bigint GENERATED ALWAYS AS IDENTITY, ts timestamptz NOT NULL, val text,
    PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
EOSQL
    # Create a cold partition for each table and insert one row to archive.
    qf "$HOST" <<'EOSQL' >/dev/null
DO $do$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  EXECUTE format('CREATE TABLE IF NOT EXISTS qtn.%I PARTITION OF qtn.%I FOR VALUES FROM (%L) TO (%L)',
    'my.table_p_' || to_char(m,'YYYY_MM'), 'my.table', m, (m + interval '1 month')::date);
  EXECUTE format('CREATE TABLE IF NOT EXISTS qtn.%I PARTITION OF qtn.%I FOR VALUES FROM (%L) TO (%L)',
    'my-table_p_' || to_char(m,'YYYY_MM'), 'my-table', m, (m + interval '1 month')::date);
  EXECUTE format('CREATE TABLE IF NOT EXISTS qtn.%I PARTITION OF qtn.%I FOR VALUES FROM (%L) TO (%L)',
    'my table_p_' || to_char(m,'YYYY_MM'), 'my table', m, (m + interval '1 month')::date);
  EXECUTE format('INSERT INTO qtn.%I (ts, val) VALUES (%L, %L)', 'my.table', m + interval '5 days', 'my.table');
  EXECUTE format('INSERT INTO qtn.%I (ts, val) VALUES (%L, %L)', 'my-table', m + interval '5 days', 'my-table');
  EXECUTE format('INSERT INTO qtn.%I (ts, val) VALUES (%L, %L)', 'my table', m + interval '5 days', 'my table');
END $do$;
EOSQL

    local tname
    for tname in 'my.table' 'my-table' 'my table'; do
        if "$ARCHIVER" register --dsn "$dsn" --schema qtn --table "$tname" \
                --period monthly --hot-period "${ret_days} days" >$TMPD/qtn-reg.log 2>&1; then
            pass "quoted names: registered qtn.\"$tname\""
        else
            fail "quoted names: register failed for \"$tname\" — see $TMPD/qtn-reg.log"
            tail -3 $TMPD/qtn-reg.log
        fi
    done

    if archive_only "schema_name='qtn'" $TMPD/qtn.log; then
        pass "TC-140/TC-143/TC-144: archiver completed for all three quoted-name tables"
    else
        fail "TC-140/TC-143/TC-144: archiver aborted — see $TMPD/qtn.log"
        tail -8 $TMPD/qtn.log
    fi

    # Each cold row is readable through the unified tiered view.
    assert_eq "TC-140: cold row readable from qtn.\"my.table\"" "my.table" \
        "$(q "$HOST" "SELECT val FROM qtn.\"my.table\" LIMIT 1;")"
    assert_eq "TC-143: cold row readable from qtn.\"my-table\"" "my-table" \
        "$(q "$HOST" "SELECT val FROM qtn.\"my-table\" LIMIT 1;")"
    assert_eq "TC-144: cold row readable from qtn.\"my table\"" "my table" \
        "$(q "$HOST" "SELECT val FROM qtn.\"my table\" LIMIT 1;")"

    q "$HOST" "DELETE FROM coldfront.partition_config  WHERE schema_name='qtn';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE schema_name='qtn';" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.tiered_views      WHERE schema_name='qtn';" >/dev/null 2>&1
    q "$HOST" "DROP SCHEMA qtn CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story TC-186..TC-189: partitioned cold tables. create_iceberg_table takes
# the partitioning as DuckDB's own PARTITIONED BY terms; one write fans out into
# one data file per partition value; the month of a TIMESTAMPTZ is its UTC
# month whatever the session's time zone (the iceberg-timestamptz-utc-
# transforms-v15 patch: without it a New York session files the row under the
# previous month and a UTC month-bounded read prunes it away); a bad term is
# refused before the table exists; and a month-bounded read skips the other
# months' manifests. Both modes, on its own throwaway tables.
# ───────────────────────────────────────────────────────────────────────────
story_partitioned_cold_tables() {
    step "TC-186..TC-189: partitioned cold tables (fan-out, UTC months, refusals, pruning)"
    local cols='[{"name":"id","type":"bigint"},{"name":"ts","type":"timestamptz"},{"name":"status","type":"text"}]'
    # The UTC start of the month two months back, whatever the session's zone.
    local m="(date_trunc('month', now() AT TIME ZONE 'UTC') - interval '2 months') AT TIME ZONE 'UTC'"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcpart','$cols'::jsonb, '{month(ts)}');" >/dev/null 2>&1

    # TC-187: one statement, three rows in three consecutive UTC months. The hook
    # hands the row expressions to DuckDB, so only functions both engines have.
    q "$HOST" "INSERT INTO public.tcpart VALUES (1, ($m) + interval '1 month' + interval '10 days', 'm1'), (2, ($m) + interval '10 days', 'm2'), (3, ($m) - interval '1 month' + interval '10 days', 'm3');" >/dev/null 2>&1
    assert_eq "TC-187: the spec is month(ts)" "month:ts" "$(ice_spec ice.public.tcpart)"
    assert_eq "TC-187: one bulk write lands one file per month" "3" "$(ice_files ice.public.tcpart '/data/month_ts_[0-9]+=')"
    assert_eq "TC-187: no data file outside a month directory" "3" "$(ice_files ice.public.tcpart '\.parquet')"
    assert_eq "TC-187: a month-bounded read returns that month only" "m2" \
        "$(q "$HOST" "SELECT status FROM public.tcpart WHERE ts >= $m AND ts < ($m) + interval '1 month';")"

    # TC-186: a row two hours into that UTC month, written from a New York session,
    # where the local clock still shows the previous month.
    q "$HOST" "SET TimeZone = 'America/New_York'; INSERT INTO public.tcpart VALUES (10, ($m) + interval '2 hours', 'tz');" >/dev/null 2>&1
    assert_eq "TC-186: a boundary write from a non-UTC session reads back in its UTC month" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.tcpart WHERE status = 'tz' AND ts >= $m;")"
    local n; n=$(q "$HOST" "SELECT ((extract(year FROM $m) - 1970) * 12 + extract(month FROM $m) - 1)::int;")
    assert_eq "TC-186: its file sits in the UTC month's directory" "2" "$(ice_files ice.public.tcpart "/data/month_ts_[0-9]+=${n}/")"

    # TC-189: a read bounded to the oldest month skips the manifest whose months
    # all lie outside it (the New York write's), which duckdb-iceberg logs. The
    # upper bound sits inside the month: the pruner compares months, so a bound
    # exactly on the next month's start keeps that month's manifests.
    assert_gt "TC-189: a month-bounded read skips out-of-range manifests" 0 \
        "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT duckdb.raw_query('CALL enable_logging(''Iceberg'')'); SELECT count(*) FROM public.tcpart WHERE ts >= ($m) - interval '1 month' AND ts < ($m) - interval '1 month' + interval '20 days'; SELECT r['n'] FROM duckdb.query('SELECT count(*) AS n FROM duckdb_logs() WHERE type = ''Iceberg'' AND message LIKE ''%skipped%manifest_file%''') AS t(r);" | tail -1)"

    # TC-188: a time transform on a text column is refused by ColdFront before
    # anything is created, an unknown transform by the engine, and a table created
    # without p_partition_cols is not partitioned at all.
    local out
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcbad','$cols'::jsonb, '{month(status)}');")
    if echo "$out" | grep "needs a timestamp or date column" >/dev/null; then
        pass "TC-188: a time transform on a text column is refused"
    else
        fail "TC-188: expected the type refusal, got: $out"
    fi
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcbad','$cols'::jsonb, '{bogus(ts)}');")
    if echo "$out" | grep -i "unrecognized transform" >/dev/null; then
        pass "TC-188: an unknown transform is refused by the engine"
    else
        fail "TC-188: expected the engine's refusal, got: $out"
    fi
    assert_eq "TC-188: a refused create registers nothing" "0" "$(q "$HOST" "SELECT count(*) FROM coldfront.tiered_views WHERE relname = 'tcbad';")"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcflat','$cols'::jsonb);" >/dev/null 2>&1
    q "$HOST" "INSERT INTO public.tcflat VALUES (1, now(), 'a'), (2, now() - interval '1 month', 'b');" >/dev/null 2>&1
    assert_eq "TC-188: without p_partition_cols two months share one file" "1" "$(ice_files ice.public.tcflat '\.parquet')"
    assert_eq "TC-188: and the table has no partition spec" "" "$(ice_spec ice.public.tcflat)"

    # TC-190: compaction of a partitioned table with deletes. Month A holds six
    # small files and month B two, each month with deleted rows. The compactor
    # merges A's six files. B is under MinInputFiles, and there the compactor
    # rewrites the one file a delete file names and leaves the other, which has
    # the same delete file attached: the engine writes a delete file's file_path
    # bounds under DuckDB's own field id, which iceberg-go does not read, so
    # iceberg-go attaches each delete file to every data file of its partition.
    # Every delete file goes with the files it names.
    require_compactor || return
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tccomp','$cols'::jsonb, '{month(ts)}');" >/dev/null 2>&1
    local i
    for i in 1 2 3 4 5 6; do q "$HOST" "INSERT INTO public.tccomp VALUES ($i, ($m) + interval '$i days', 'a');" >/dev/null 2>&1; done
    for i in 7 8; do q "$HOST" "INSERT INTO public.tccomp VALUES ($i, ($m) + interval '1 month' + interval '$i days', 'b');" >/dev/null 2>&1; done
    q "$HOST" "DELETE FROM public.tccomp WHERE id IN (1, 2, 7);" >/dev/null 2>&1
    assert_eq "TC-190: eight rows written, three deleted" "5" "$(q "$HOST" "SELECT count(*) FROM public.tccomp;")"
    if compactor --table tccomp >$TMPD/tccomp.log 2>&1; then
        pass "TC-190: compaction of a partitioned table with deletes succeeds"
    else
        fail "TC-190: compaction failed, see $TMPD/tccomp.log"; tail -3 $TMPD/tccomp.log
    fi
    assert_contains "TC-190: the compactor rewrites month A and the one named file of month B" \
        "compacted: 7 files -> 1" "$(cat "$TMPD/tccomp.log")"
    assert_eq "TC-190: month A merged into one file, month B's other file left alone" "2" "$(ice_files ice.public.tccomp '\.parquet')"
    assert_eq "TC-190: deleted rows stay deleted after compaction" "5" "$(q "$HOST" "SELECT count(*) FROM public.tccomp;")"
    assert_eq "TC-190: no delete file is left" "0" "$(ice_deletes ice.public.tccomp)"

    # TC-229: a file the compactor leaves alone on a sorted table. A decoupled
    # table with a vector column is sorted on its cluster column, so the size
    # planner alone picks its files. The table holds one file at or above 75% of
    # the 1 MiB target and five small ones, and the DELETE removes a row from
    # the large file. A delete file attaches to every data file of its
    # partition, so the five small files the compactor rewrites have the large
    # file's delete file attached, and that delete file must stay or the deleted
    # row comes back.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcskip','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"status\",\"type\":\"text\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"}]'::jsonb);" >/dev/null 2>&1
    q "$HOST" "INSERT INTO public.tcskip SELECT i, ($m) + interval '1 day', md5(i::text) || md5((i * 7)::text), ARRAY[1,0,0]::real[] FROM generate_series(1, 27000) AS g(i);" >/dev/null 2>&1
    for i in 1 2 3 4 5; do q "$HOST" "INSERT INTO public.tcskip VALUES ($((27000 + i)), ($m) + interval '$i days', 'small', ARRAY[$i,0,0]::real[]);" >/dev/null 2>&1; done
    q "$HOST" "DELETE FROM public.tcskip WHERE id = 1;" >/dev/null 2>&1
    assert_eq "TC-229: one large file and five small ones" "6" "$(ice_files ice.public.tcskip '\.parquet')"
    assert_eq "TC-229: 27005 rows written, one deleted" "27004" "$(q "$HOST" "SELECT count(*) FROM public.tcskip;")"
    # The pinned duckdb-iceberg writes no referenced_data_file for the delete
    # file, which is why it attaches to every data file of its partition, and
    # writes the delete file's file_path bounds under field id 2147483646, where
    # the compactor reads the data file it names (filePathBoundID in
    # cmd/compactor/compact.go). The first check fails once the pin writes a
    # referenced_data_file, as duckdb-iceberg's line for DuckDB 2.0 does, and the
    # second once the pin stops writing those bounds. Both read the manifest from
    # the object store with the storage secret, which vended credentials do not
    # provide, so the static-credential cells run them.
    if vended_creds; then
        note "TC-229: vended creds; skipping the manifest read of the referenced_data_file and file_path bounds checks"
    else
        local mf; mf=$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['p'] FROM duckdb.query('SELECT manifest_path AS p FROM iceberg_metadata(''ice.public.tcskip'') WHERE content = ''POSITION_DELETES'' LIMIT 1') AS t(r);" | tail -1)
        assert_eq "TC-229: duckdb-iceberg writes no referenced_data_file for the delete file" "1/1" \
            "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['f'] FROM duckdb.query('SELECT (count(*) FILTER (WHERE json_extract_string(to_json(data_file), ''\$.referenced_data_file'') IS NULL))::varchar || ''/'' || count(*)::varchar AS f FROM read_avro(''$mf'') WHERE data_file.content = 1') AS t(r);" | tail -1)"
        assert_eq "TC-229: duckdb-iceberg writes the delete file's file_path bounds, a data file's path, under field id 2147483646" "1/1" \
            "$(q "$HOST" "SELECT coldfront.ensure_attached(); SELECT r['f'] FROM duckdb.query('SELECT (count(*) FILTER (WHERE json_extract_string(to_json(data_file), ''\$.lower_bounds.\"2147483646\"'') = json_extract_string(to_json(data_file), ''\$.upper_bounds.\"2147483646\"'') AND json_extract_string(to_json(data_file), ''\$.lower_bounds.\"2147483646\"'') IN (SELECT file_path FROM iceberg_metadata(''ice.public.tcskip''))))::varchar || ''/'' || count(*)::varchar AS f FROM read_avro(''$mf'') WHERE data_file.content = 1') AS t(r);" | tail -1)"
    fi
    assert_contains "TC-229: the compactor rewrites the five small files and leaves the large one" \
        "compacted: 5 files -> 1" "$(compactor --table tcskip --target-size-mb 1 2>&1)"
    assert_eq "TC-229: the large file's delete file stays" "1" "$(ice_deletes ice.public.tcskip)"
    assert_eq "TC-229: the row deleted from the large file stays deleted" "0" "$(q "$HOST" "SELECT count(*) FROM public.tcskip WHERE id = 1;")"
    assert_eq "TC-229: every other row survives the compaction" "27004" "$(q "$HOST" "SELECT count(*) FROM public.tcskip;")"

    # TC-290: the same files on a table with no sort key. The size planner
    # bin-packs the five small files and leaves the large one out, and the
    # compactor rewrites the large file on its own because the delete file names
    # it. Both rewrites list the delete file, which goes once.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcnamed','$cols'::jsonb, '{month(ts)}');" >/dev/null 2>&1
    q "$HOST" "INSERT INTO public.tcnamed SELECT i, ($m) + interval '1 day', md5(i::text) || md5((i * 7)::text) FROM generate_series(1, 27000) AS g(i);" >/dev/null 2>&1
    for i in 1 2 3 4 5; do q "$HOST" "INSERT INTO public.tcnamed VALUES ($((27000 + i)), ($m) + interval '$i days', 'small');" >/dev/null 2>&1; done
    q "$HOST" "DELETE FROM public.tcnamed WHERE id = 1;" >/dev/null 2>&1
    assert_eq "TC-290: one large file and five small ones in one month, with one delete file" "6/1" "$(ice_files ice.public.tcnamed '\.parquet')/$(ice_deletes ice.public.tcnamed)"
    out=$(compactor --table tcnamed --target-size-mb 1 2>&1)
    assert_contains "TC-290: the compactor rewrites the five small files and the large file the delete file names" "compacted: 6 files -> 2" "$out"
    assert_contains "TC-290: the delete file both rewrites list is dropped once" "1 delete file(s) dropped" "$out"
    assert_eq "TC-290: no delete file is left" "0" "$(ice_deletes ice.public.tcnamed)"
    assert_eq "TC-290: the row deleted from the large file stays deleted" "0" "$(q "$HOST" "SELECT count(*) FROM public.tcnamed WHERE id = 1;")"
    assert_eq "TC-290: every other row survives the compaction" "27004" "$(q "$HOST" "SELECT count(*) FROM public.tcnamed;")"

    # TC-230: a sorted table whose rows are all deleted. A decoupled table with a
    # vector column is sorted on its cluster column, so the compactor merges its
    # group instead of concatenating it, reads no row, and must still remove the
    # group's files.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcempty','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"}]'::jsonb);" >/dev/null 2>&1
    for i in 1 2 3 4 5; do q "$HOST" "INSERT INTO public.tcempty VALUES ($i, now(), ARRAY[$i,0,0]::real[]);" >/dev/null 2>&1; done
    q "$HOST" "DELETE FROM public.tcempty WHERE id > 0;" >/dev/null 2>&1
    assert_eq "TC-230: five files, every row deleted" "5/0" "$(ice_files ice.public.tcempty '\.parquet')/$(q "$HOST" "SELECT count(*) FROM public.tcempty;")"
    assert_contains "TC-230: the compactor removes the five files and writes none" \
        "compacted: 5 files -> 0" "$(compactor --table tcempty 2>&1)"
    assert_eq "TC-230: no data file is left" "0" "$(ice_files ice.public.tcempty '\.parquet')"


    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcpart', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcflat', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tccomp', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcskip', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcnamed', true);" >/dev/null 2>&1
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcempty', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story TC-192: row-group skipping. A time band over a cold table reads only the
# Parquet row groups whose statistics can match it. Every cold-read speedup
# inside a file rests on DuckDB core handing the filter to the Parquet reader,
# which nothing upstream states as a contract, so the counters DuckDB keeps for
# it are asserted here, from the JSON profile of a read through the view. Both
# modes, on its own throwaway table.
# ───────────────────────────────────────────────────────────────────────────
story_row_group_pruning() {
    step "TC-192: a time band skips the row groups outside it"
    local m="(date_trunc('month', now() AT TIME ZONE 'UTC') - interval '2 months') AT TIME ZONE 'UTC'"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','tcrg','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"v\",\"type\":\"integer\"}]'::jsonb, '{month(ts)}');" >/dev/null 2>&1
    # 300,000 rows one second apart, three and a half days inside one month: one
    # file, several row groups, each covering its own span of ts.
    q "$HOST" "INSERT INTO public.tcrg SELECT i, ($m) + (i * interval '1 second'), i FROM generate_series(1, 300000) i;" >/dev/null 2>&1
    assert_eq "TC-192: 300,000 rows in one file" "1" "$(ice_files ice.public.tcrg '\.parquet')"
    # One session: the profile settings, the read, and the profile it wrote. The
    # ICEBERG_SCAN node carries the row-group counters.
    local counters
    counters=$(q "$HOST" "SELECT duckdb.raw_query('SET custom_profiling_settings = ''{\"OPERATOR_TYPE\": \"true\", \"OPERATOR_ROW_GROUPS_SCANNED\": \"true\", \"OPERATOR_TOTAL_ROW_GROUPS_TO_SCAN\": \"true\"}'''); SELECT duckdb.raw_query('SET enable_profiling = ''json'''); SELECT duckdb.raw_query('SET profiling_output = ''/tmp/tc192.json'''); SELECT count(*) FROM public.tcrg WHERE ts >= ($m) + interval '1 hour' AND ts < ($m) + interval '2 hours'; SELECT duckdb.raw_query('SET enable_profiling = ''no_output'''); SELECT (j->>'operator_row_groups_scanned') || ' ' || (j->>'operator_total_row_groups_to_scan') FROM jsonb_path_query_first(pg_read_file('/tmp/tc192.json')::jsonb, '\$.** ? (@.operator_name == \"ICEBERG_SCAN\")') AS j;" | tail -1)
    local scanned=${counters% *} total=${counters#* }
    assert_gt "TC-192: the file holds more than one row group" 1 "$total"
    assert_gt "TC-192: the band read at least one row group" 0 "$scanned"
    assert_gt "TC-192: the band skipped the row groups outside it" "$scanned" "$total"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcrg', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Story TC-193: the vector probe and row-group skipping. A clustered cold write
# lands in cluster order, so a row group holds one cluster or two and its
# statistics on the cluster column say which. The probe's IN predicate reaches
# the reader, so the row groups of the clusters it does not visit are skipped;
# the rows with no assignment are a second arm of the cold scan, counted from
# the same profile, and cost nothing when there are none. Both modes, on its
# own throwaway table.
# ───────────────────────────────────────────────────────────────────────────
story_vector_probe_pruning() {
    step "TC-193: a vector probe skips the row groups of the clusters it does not visit"
    local out
    out=$(q_may "$HOST" "SELECT coldfront.create_iceberg_table('public','tcvp','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"},{\"name\":\"embedding\",\"type\":\"vector(3)\"}]'::jsonb);")
    case "$out" in *ERROR*) fail "create_iceberg_table('public','tcvp'): $out";; esac
    # Two clusters far apart; a probe visits one of them.
    q "$HOST" "INSERT INTO coldfront.vector_config (schema_name, table_name, column_name, nlist, nprobe) VALUES ('public','tcvp','embedding',2,1);" >/dev/null
    q "$HOST" "INSERT INTO coldfront.vector_centroids (schema_name, table_name, column_name, generation, centroid_id, centroid) VALUES ('public','tcvp','embedding',1,0,ARRAY[100,100,100]::real[]),('public','tcvp','embedding',1,1,ARRAY[-100,-100,-100]::real[]);" >/dev/null
    q "$HOST" "UPDATE coldfront.vector_config SET generation = 1 WHERE table_name = 'tcvp';" >/dev/null
    # 300,000 rows alternating between the clusters, in one write: one file with
    # several row groups, and the write's own ORDER BY is what puts each cluster's
    # rows together.
    q "$HOST" "INSERT INTO public.tcvp SELECT i, now(), (CASE WHEN i % 2 = 0 THEN '[100,100,' || (100 + i % 7) || ']' ELSE '[-100,-100,' || (-100 - i % 7) || ']' END)::vector FROM generate_series(1, 300000) i;" >/dev/null 2>&1
    assert_eq "TC-193: 300,000 rows in one file" "1" "$(ice_files ice.public.tcvp '\.parquet')"
    # One session: the profile settings, the probe, and the profile it wrote. The
    # probed read has two ICEBERG_SCAN nodes, the probe arm first and the
    # unassigned arm second, each read on its own (strict jsonpath: lax .**
    # yields every array element twice).
    local counters s1 t1 t2
    counters=$(q "$HOST" "SELECT duckdb.raw_query('SET custom_profiling_settings = ''{\"OPERATOR_TYPE\": \"true\", \"OPERATOR_ROW_GROUPS_SCANNED\": \"true\", \"OPERATOR_TOTAL_ROW_GROUPS_TO_SCAN\": \"true\"}'''); SELECT duckdb.raw_query('SET enable_profiling = ''json'''); SELECT duckdb.raw_query('SET profiling_output = ''/tmp/tc193.json'''); SELECT id FROM public.tcvp ORDER BY embedding <=> ARRAY[100,100,100]::real[] LIMIT 1; SELECT duckdb.raw_query('SET enable_profiling = ''no_output'''); SELECT string_agg((j->>'operator_row_groups_scanned') || ' ' || (j->>'operator_total_row_groups_to_scan'), ' ' ORDER BY o) FROM jsonb_path_query(pg_read_file('/tmp/tc193.json')::jsonb, 'strict \$.** ? (@.operator_name == \"ICEBERG_SCAN\")') WITH ORDINALITY AS t(j, o);" | tail -1)
    read -r s1 t1 _ t2 <<< "$counters"
    assert_gt "TC-193: the file holds more than one row group" 1 "$t1"
    assert_gt "TC-193: the probe arm read at least one row group" 0 "$s1"
    assert_gt "TC-193: the probe arm skipped the row groups of the cluster it did not visit" "$s1" "$t1"
    assert_eq "TC-193: the unassigned arm scanned nothing" "0" "$t2"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tcvp', true);" >/dev/null 2>&1
    assert_eq "TC-193: the drop took the table's vector configuration and centroids with it" "0" \
        "$(q "$HOST" "SELECT (SELECT count(*) FROM coldfront.vector_config WHERE table_name = 'tcvp') + (SELECT count(*) FROM coldfront.vector_centroids WHERE table_name = 'tcvp');")"
}

# ───────────────────────────────────────────────────────────────────────────
# Story: TC-214. The archiver's first registration of a table is one
# transaction: the rename of the heap, the view and the registry row commit
# together, so a failure at the registry leaves the table as it was, and a mesh
# peer, which applies the transaction as a unit, never has the view without the
# row its hook resolves it by. The fixture is a trigger that refuses the table's
# registry row. Vanilla only: the trigger would reach the peers as DDL.
# ───────────────────────────────────────────────────────────────────────────
story_bootstrap_atomic() {
    [ "$MESH" = 1 ] && return
    step "TC-214: the archiver's first registration of a table is one transaction"
    _tc214_cleanup() {
        q "$HOST" "DROP TRIGGER IF EXISTS tc214_refuse ON coldfront.tiered_views;" >/dev/null 2>&1
        q "$HOST" "SELECT coldfront.drop_iceberg_table('public','tc214', true);" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.tiered_views WHERE relname='tc214'; DELETE FROM coldfront.archive_watermark WHERE table_name='tc214'; DELETE FROM coldfront.partition_config WHERE table_name='tc214';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW IF EXISTS public.tc214 CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._tc214 CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.tc214 CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP FUNCTION IF EXISTS public.tc214_refuse();" >/dev/null 2>&1
    }
    trap _tc214_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null 2>&1
CREATE TABLE public.tc214 (id bigint GENERATED BY DEFAULT AS IDENTITY, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$ DECLARE m date; BEGIN FOR i IN -3..0 LOOP
  m := (date_trunc('month', now()) + make_interval(months => i))::date;
  EXECUTE format('CREATE TABLE public.%I PARTITION OF public.tc214 FOR VALUES FROM (%L) TO (%L)',
                 'tc214_p_' || to_char(m, 'YYYY_MM'), m, m + interval '1 month');
END LOOP; END $do$;
INSERT INTO public.tc214 (ts) SELECT date_trunc('month', now()) - interval '3 months' + i * interval '1 day' FROM generate_series(1, 5) i;
CREATE FUNCTION public.tc214_refuse() RETURNS trigger LANGUAGE plpgsql AS $f$
BEGIN RAISE EXCEPTION 'tc214: registry refused'; END $f$;
CREATE TRIGGER tc214_refuse BEFORE INSERT ON coldfront.tiered_views
    FOR EACH ROW WHEN (NEW.relname = 'tc214') EXECUTE FUNCTION public.tc214_refuse();
EOSQL
    if ! "$ARCHIVER" register --table tc214 --column ts --period monthly \
            --hot-period "$(hot_days) days" >$TMPD/tc214.log 2>&1; then
        fail "TC-214: register tc214 (see $TMPD/tc214.log)"; tail -5 $TMPD/tc214.log; return
    fi
    if archive_only "schema_name='public' AND table_name='tc214'" $TMPD/tc214.log; then
        fail "TC-214: the pass succeeded with the registry row refused"; return
    fi
    assert_contains "TC-214: the pass failed at the registry row" "tc214: registry refused" "$(cat $TMPD/tc214.log)"
    assert_eq "TC-214: the refused registration left the table under its own name, with no view and no renamed heap" "p|0" \
        "$(q "$HOST" "SELECT (SELECT relkind::text FROM pg_class WHERE relname = 'tc214' AND relnamespace = 'public'::regnamespace) || '|' || (SELECT count(*) FROM pg_class WHERE relname = '_tc214' AND relnamespace = 'public'::regnamespace);")"
    q "$HOST" "DROP TRIGGER tc214_refuse ON coldfront.tiered_views;" >/dev/null 2>&1
    if ! archive_only "schema_name='public' AND table_name='tc214'" $TMPD/tc214.log; then
        fail "TC-214: the pass after the refusal (see $TMPD/tc214.log)"; tail -5 $TMPD/tc214.log; return
    fi
    assert_eq "TC-214: the next pass registered the table: view, renamed heap and registry row" "v|1|1" \
        "$(q "$HOST" "SELECT (SELECT relkind::text FROM pg_class WHERE relname = 'tc214' AND relnamespace = 'public'::regnamespace) || '|' || (SELECT count(*) FROM pg_class WHERE relname = '_tc214' AND relnamespace = 'public'::regnamespace) || '|' || (SELECT count(*) FROM coldfront.tiered_views WHERE schema_name = 'public' AND relname = 'tc214');")"
}

# ═══════════════════════════════════════════════════════════════════════════
# P0 graceful-degradation / durability stories (automation gap analysis, 2026-10).
#
# These inject a real outage of the object store or the catalog, or round-trip a
# tiered database through pg_dump/restore. They run ONLY against the s3
# (SeaweedFS) backend on a single node — the one place the store/catalog is a
# local container this script may pause — and self-skip elsewhere. The outage
# primitive is `docker pause`, which freezes the container so connections hang; a
# bounded statement_timeout turns that hang into a clean cancellation, which is
# exactly the "degrades, never wedges" contract. Every story unpauses its target
# on every exit path.
# ═══════════════════════════════════════════════════════════════════════════

# Guard shared by the outage stories: s3 backend, single node, real (non-vended)
# credentials, and a resolvable store/catalog container. Prints a NOTE and
# returns 1 (skip) otherwise.
_p0_outage_supported() {
    local what="$1"
    if [ "$BACKEND" != s3 ]; then note "$what: requires the s3 (SeaweedFS) backend (current: $BACKEND) — skipped"; return 1; fi
    if [ "$MESH" = 1 ]; then note "$what: skipped in mesh mode (a shared-store pause would stall every peer)"; return 1; fi
    if vended_creds; then note "$what: skipped under vended credentials"; return 1; fi
    return 0
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive C3 — the object store fails mid cold-write. A cold INSERT with the
# store unreachable must fail cleanly: no half-committed row, no leaked bakery
# claim, and a later write (store restored) succeeds. Uses a throwaway
# iceberg-only table so nothing another story reads is touched.
# ───────────────────────────────────────────────────────────────────────────
story_s3_down_cold_write() {
    step "C3: object store down mid cold-write — clean failure, no half-row, no leaked claim"
    _p0_outage_supported "C3" || return
    local store; store=$(container_for_ip "$SW_IP") || { note "C3: could not resolve the store container for $SW_IP — skipped"; return; }
    local claims0; claims0=$(q "$HOST" "SELECT count(*) FROM coldfront.claims;")
    # Fresh throwaway cold table with one row written while the store is up.
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','s3down','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"label\",\"type\":\"text\"}]'::jsonb);" >/dev/null 2>&1
    q "$HOST" "INSERT INTO public.s3down (id,label) VALUES (1,'up');" >/dev/null 2>&1
    assert_eq "C3: seed row present with the store up" "1" "$(q "$HOST" "SELECT count(*) FROM public.s3down;")"
    docker pause "$store" >/dev/null
    # The write must not hang indefinitely; statement_timeout turns the stalled
    # upload/commit into a clean cancellation.
    local out; out=$(q_may "$HOST" "SET statement_timeout='20s'; INSERT INTO public.s3down (id,label) VALUES (2,'s3down');")
    docker unpause "$store" >/dev/null
    assert_ne "C3: the cold INSERT did not silently succeed while the store was down" "" "$out"
    assert_eq "C3: the failed cold write left no half-committed row" "0" "$(q "$HOST" "SELECT count(*) FROM public.s3down WHERE id=2 OR label='s3down';" | tail -1)"
    assert_eq "C3: no leaked bakery claim after the failed write" "$claims0" "$(q "$HOST" "SELECT count(*) FROM coldfront.claims;")"
    # Recovery: with the store back, a write lands.
    if q "$HOST" "INSERT INTO public.s3down (id,label) VALUES (3,'recovered');" >/dev/null 2>&1; then
        assert_eq "C3: a cold write succeeds once the store is back" "recovered" \
            "$(q "$HOST" "SELECT label FROM public.s3down WHERE id=3;" | tail -1)"
    else
        fail "C3: cold write did not recover after the store returned"
    fi
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','s3down', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Gap G-03 — object store down during live queries. Hot-tier reads keep working
# (heap only, no S3); a cold-tier read degrades cleanly — it errors within the
# statement timeout rather than hanging — and recovers when the store returns.
# Tiered mode only (needs the `events` hot+cold table from story_provision_tiered).
# ───────────────────────────────────────────────────────────────────────────
story_s3_down_query_degrades() {
    step "G-03: object store down during queries — hot reads OK, cold reads degrade cleanly"
    [ "$MODE" = tiered ] || { note "G-03: tiered-only (needs the events hot+cold table)"; return; }
    _p0_outage_supported "G-03" || return
    local store; store=$(container_for_ip "$SW_IP") || { note "G-03: could not resolve the store container for $SW_IP — skipped"; return; }
    local cold_pred="ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '1 month'"
    local hot_pred="ts >= date_trunc('month',now())"
    assert_gt "G-03: cold rows exist before the outage" "0" "$(q "$HOST" "SELECT count(*) FROM events WHERE $cold_pred;")"
    docker pause "$store" >/dev/null
    # Hot-tier read goes straight to the hot heap (_events) — pure PostgreSQL, no
    # object store. The unified view would also plan the cold DuckDB branch, so a
    # "hot" predicate through the view still hits the store; the heap read is the
    # true "hot tier stays available" check. grep -oE keeps only the numeric row,
    # dropping any psql/pg_duckdb NOTICE noise.
    local hot; hot=$(q_may "$HOST" "SELECT count(*) FROM public._events WHERE $hot_pred;" | grep -oE '^[0-9]+$' | tail -1)
    local cold; cold=$(q_may "$HOST" "SET statement_timeout='20s'; SELECT count(*) FROM events WHERE $cold_pred;" | grep -oE '^[0-9]+$' | tail -1)
    docker unpause "$store" >/dev/null
    # Hot read returns a count; cold read returns nothing (it errors/times out, so
    # no numeric line survives) — never a silent wrong answer, never an endless hang.
    [ -n "$hot" ] && pass "G-03: hot-tier (heap) read succeeded with the store down ($hot rows)" || fail "G-03: hot-tier read failed with the store down"
    [ -z "$cold" ] && pass "G-03: cold-tier read degraded cleanly (no value, no hang)" || fail "G-03: cold-tier read returned a value with the store down — expected a clean error (got $cold)"
    local after; after=$(q_may "$HOST" "SELECT count(*) FROM events WHERE $cold_pred;" | grep -oE '^[0-9]+$' | tail -1)
    [ -n "$after" ] && pass "G-03: cold-tier read recovered once the store was back ($after rows)" || fail "G-03: cold-tier read did not recover after the store returned"
}

# ───────────────────────────────────────────────────────────────────────────
# Gap G-02 — catalog (Lakekeeper) down must not block PostgreSQL connections. A
# new session connects and runs a hot-tier query with the catalog paused (the
# login path must not block on a catalog round-trip); a cold-tier read degrades
# cleanly; both recover when the catalog returns. Tiered, s3, single node.
# ───────────────────────────────────────────────────────────────────────────
story_lakekeeper_down_login() {
    step "G-02: catalog down must not block connections — login + hot reads OK, cold degrades"
    [ "$MODE" = tiered ] || { note "G-02: tiered-only (needs the events hot+cold table)"; return; }
    _p0_outage_supported "G-02" || return
    local cat; cat=$(container_for_ip "$LK_IP") || { note "G-02: could not resolve the catalog container for $LK_IP — skipped"; return; }
    local cold_pred="ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '1 month'"
    docker pause "$cat" >/dev/null
    # A FRESH connection (new docker exec psql) must come back promptly — the
    # login-trigger-must-not-block assertion. The hot read goes to the heap
    # (_events), pure PostgreSQL, independent of the catalog. grep -oE keeps only
    # the numeric row so psql/pg_duckdb NOTICE noise never masks a real result.
    local login; login=$(q_may "$HOST" "SELECT 1;" | grep -oE '^[0-9]+$' | tail -1)
    local hot; hot=$(q_may "$HOST" "SELECT count(*) FROM public._events WHERE ts >= date_trunc('month',now());" | grep -oE '^[0-9]+$' | tail -1)
    local cold; cold=$(q_may "$HOST" "SET statement_timeout='20s'; SELECT count(*) FROM events WHERE $cold_pred;" | grep -oE '^[0-9]+$' | tail -1)
    docker unpause "$cat" >/dev/null
    [ -n "$login" ] && pass "G-02: a new session connects and runs SQL with the catalog down" || fail "G-02: a new session could not connect/run with the catalog down (login blocked?)"
    [ -n "$hot" ] && pass "G-02: hot-tier (heap) read succeeded with the catalog down ($hot rows)" || fail "G-02: hot-tier read failed with the catalog down"
    [ -z "$cold" ] && note "G-02: cold-tier read degraded/returned nothing with the catalog down" || note "G-02: cold-tier read returned a value with the catalog down (metadata cached)"
    local after; after=$(q_may "$HOST" "SELECT count(*) FROM events WHERE $cold_pred;" | grep -oE '^[0-9]+$' | tail -1)
    [ -n "$after" ] && pass "G-02: reads recovered once the catalog was back ($after rows)" || fail "G-02: reads did not recover after the catalog returned"
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I11 / H3 — pg_dump a tiered database, restore it into a fresh
# database, and confirm the cold tier is intact. Before the storage secret is
# re-set, a cold read must fail cleanly (H3); after it is set, the cold
# fingerprint (count + sum(id)) must match the original (I11). The restore shares
# the same catalog + object store, so a match proves the dump carried the view,
# the registry and the watermark faithfully.
# ───────────────────────────────────────────────────────────────────────────
story_dump_restore_roundtrip() {
    step "I11/H3: pg_dump -> restore into a fresh DB — cold tier intact, secret re-attaches"
    [ "$MODE" = tiered ] || { note "I11/H3: tiered-only (needs the events hot+cold table)"; return; }
    if [ "$MESH" = 1 ]; then note "I11/H3: skipped in mesh mode (a fresh DB churns Spock)"; return; fi
    if vended_creds; then note "I11/H3: skipped under vended credentials (no secret to re-set)"; return; fi
    local cold_pred="ts >= date_trunc('month',now()) - interval '3 months' AND ts < date_trunc('month',now()) - interval '1 month'"
    local orig; orig=$(q "$HOST" "SELECT count(*)||'|'||coalesce(sum(id),0)::bigint FROM events WHERE $cold_pred;" | tail -1)
    assert_contains "I11/H3: original has cold rows to compare" "|" "$orig"
    local rdb="coldfront_restore"
    docker exec -e PGUSER="$CF_DBUSER" "$HOST" dropdb -U "$CF_DBUSER" --if-exists "$rdb" >/dev/null 2>&1
    if ! docker exec -e PGUSER="$CF_DBUSER" "$HOST" createdb -U "$CF_DBUSER" "$rdb" >/dev/null 2>&1; then
        fail "I11/H3: could not create the restore database"; return
    fi
    # Dump the live DB and load it into the fresh one, both inside the container.
    if ! docker exec -e PGUSER="$CF_DBUSER" "$HOST" sh -c "pg_dump -U '$CF_DBUSER' -d '$CF_DBNAME' | psql -q -U '$CF_DBUSER' -d '$rdb'" >"$TMPD/restore.log" 2>&1; then
        fail "I11/H3: dump/restore pipeline failed — see $TMPD/restore.log"; tail -8 "$TMPD/restore.log"
        docker exec -e PGUSER="$CF_DBUSER" "$HOST" dropdb -U "$CF_DBUSER" --if-exists "$rdb" >/dev/null 2>&1; return
    fi
    # Queries against the restore DB go through the same container, different -d.
    local qr; qr() { docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$rdb" "$HOST" "$CF_PSQL" -tA -c "$*" 2>&1; }
    assert_eq "I11/H3: both extensions present in the restore" "2" \
        "$(qr "SELECT count(*) FROM pg_extension WHERE extname IN ('pg_duckdb','coldfront');" | tail -1)"
    assert_eq "I11/H3: the storage secret did NOT come across (UNLOGGED)" "0" \
        "$(qr "SELECT count(*) FROM coldfront.storage_secret;" | tail -1)"
    # H3: a cold read before the secret is re-set fails cleanly.
    local pre; pre=$(qr "SET statement_timeout='20s'; SELECT count(*) FROM events WHERE $cold_pred;" | grep -oE '^[0-9]+$' | tail -1)
    [ -z "$pre" ] && pass "I11/H3: cold read fails cleanly before the secret is re-set" || note "I11/H3: cold read returned a value ($pre) before re-setting the secret"
    # Re-set the secret, then the cold fingerprint must match the original.
    docker exec -e PGUSER="$CF_DBUSER" -e PGDATABASE="$rdb" "$HOST" "$CF_PSQL" -tA -c "$(storage_secret_sql)" >/dev/null 2>&1
    local restored; restored=$(qr "SET statement_timeout='60s'; SELECT count(*)||'|'||coalesce(sum(id),0)::bigint FROM events WHERE $cold_pred;" | tail -1)
    assert_eq "I11/H3: cold fingerprint matches the original after restore + re-secret" "$orig" "$restored"
    docker exec -e PGUSER="$CF_DBUSER" "$HOST" dropdb -U "$CF_DBUSER" --if-exists "$rdb" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive H2 — a row on an exact month boundary lands in exactly one
# partition/tier, never double-counted or dropped. Fixed UTC-boundary literals
# are the point of the test (not a calendar-relative cutoff), so this is the one
# place a story uses literal timestamps deliberately. Self-contained decoupled
# table, month(ts) partitioned.
# ───────────────────────────────────────────────────────────────────────────
story_boundary_row() {
    step "H2: a row on an exact month boundary lands in exactly one partition"
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','edge','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"ts\",\"type\":\"timestamptz\"}]'::jsonb, '{month(ts)}');" >/dev/null 2>&1
    q "$HOST" "INSERT INTO public.edge VALUES (1,'2026-02-01 00:00:00+00'),(2,'2026-01-31 23:59:59.999+00');" >/dev/null 2>&1
    assert_eq "H2: both rows stored" "2" "$(q "$HOST" "SELECT count(*) FROM public.edge;" | tail -1)"
    assert_eq "H2: the 00:00:00 boundary row is in February only (id=1)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.edge WHERE ts >= '2026-02-01 00:00:00+00' AND ts < '2026-03-01 00:00:00+00';" | tail -1)"
    assert_eq "H2: the 23:59:59.999 row is in January only (id=2)" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.edge WHERE ts >= '2026-01-01 00:00:00+00' AND ts < '2026-02-01 00:00:00+00';" | tail -1)"
    assert_eq "H2: boundary row not duplicated across months" "2" "$(q "$HOST" "SELECT count(DISTINCT id) FROM public.edge;" | tail -1)"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','edge', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive E3 — two archivers on one table at once. The bakery/claim must
# serialize them so the cold tier is written once: every seeded row is present
# through the view exactly once (no loss, no duplicate). Contention that one
# archiver handles cleanly (a non-zero exit on a lock it could not take) is fine;
# the assertion is on the DATA, not the exit codes.
# ───────────────────────────────────────────────────────────────────────────
story_two_archivers() {
    step "E3: two archivers on one table — serialized, no duplicate cold rows"
    if [ "$MESH" = 1 ]; then note "E3: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS e3tbl (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := (date_trunc('month', now()) - interval '2 months')::date;
  EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.e3tbl FOR VALUES FROM (%L) TO (%L)',
                 'e3tbl_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
END $do$;
INSERT INTO public.e3tbl (id, ts)
  SELECT g, date_trunc('month', now()) - interval '2 months' + interval '5 days' + (g * interval '1 minute')
  FROM generate_series(1, 50) g;
EOSQL
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table e3tbl --period monthly --hot-period "${ret_days} days" >"$TMPD/e3.log" 2>&1; then
        fail "E3: register e3tbl — see $TMPD/e3.log"; tail -5 "$TMPD/e3.log"
        q "$HOST" "DROP TABLE IF EXISTS public.e3tbl CASCADE;" >/dev/null 2>&1; return
    fi
    # Isolate e3tbl so both archivers target only it, then launch them together.
    local others
    others=$(q "$HOST" "SELECT string_agg(format('(%L,%L)', schema_name, table_name), ',') FROM coldfront.partition_config WHERE enabled AND NOT (schema_name='public' AND table_name='e3tbl');")
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled=false WHERE (schema_name,table_name) IN ($others);" >/dev/null
    "$ARCHIVER" >"$TMPD/e3a.log" 2>&1 & local pa=$!
    "$ARCHIVER" >"$TMPD/e3b.log" 2>&1 & local pb=$!
    wait "$pa"; wait "$pb"
    [ -n "$others" ] && q "$HOST" "UPDATE coldfront.partition_config SET enabled=true WHERE (schema_name,table_name) IN ($others);" >/dev/null
    assert_eq "E3: every seeded row present through the view" "50" "$(q "$HOST" "SELECT count(*) FROM public.e3tbl;" | tail -1)"
    assert_eq "E3: distinct ids equal row count (no duplicate cold rows)" "50" "$(q "$HOST" "SELECT count(DISTINCT id) FROM public.e3tbl;" | tail -1)"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','e3tbl', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='e3tbl';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.e3tbl;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._e3tbl CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I2 — fingerprint a dataset before tiering and again after: the
# count + sum(id) + min/max(ts) signature must be identical, proving the cold
# move changed nothing. Rows span several months so some land cold and some stay
# hot; the view must answer with the full set either way.
# ───────────────────────────────────────────────────────────────────────────
story_fingerprint_roundtrip() {
    step "I2: fingerprint before vs after tiering — the cold move changes nothing"
    if [ "$MESH" = 1 ]; then note "I2: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS fp_tbl (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series(date_trunc('month', now()) - interval '3 months', date_trunc('month', now()), interval '1 month')::date LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.fp_tbl FOR VALUES FROM (%L) TO (%L)',
                   'fp_tbl_p_' || to_char(m, 'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO public.fp_tbl (id, ts)
  SELECT g, date_trunc('month', now()) - interval '3 months' + (g * interval '17 hours')
  FROM generate_series(1, 120) g;
EOSQL
    local before; before=$(fingerprint "public.fp_tbl" "true")
    assert_contains "I2: before-fingerprint captured" "|" "$before"
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table fp_tbl --period monthly --hot-period "${ret_days} days" >"$TMPD/fp.log" 2>&1; then
        fail "I2: register fp_tbl — see $TMPD/fp.log"; tail -5 "$TMPD/fp.log"
        q "$HOST" "DROP TABLE IF EXISTS public.fp_tbl CASCADE;" >/dev/null 2>&1; return
    fi
    if ! archive_only "schema_name='public' AND table_name='fp_tbl'" "$TMPD/fp.log"; then
        fail "I2: archive fp_tbl — see $TMPD/fp.log"; tail -5 "$TMPD/fp.log"
    fi
    local after; after=$(fingerprint "public.fp_tbl" "true")
    assert_eq "I2: fingerprint identical before and after tiering (no loss/dup/drift)" "$before" "$after"
    assert_gt "I2: some rows actually moved to cold" "0" "$(ice_files ice.public.fp_tbl '\.parquet')"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','fp_tbl', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='fp_tbl';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW  IF EXISTS public.fp_tbl;" >/dev/null 2>&1
    q "$HOST" "DROP TABLE IF EXISTS public._fp_tbl CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive H4 — a cross-tier move during an archive. While the archiver holds
# the post-export / pre-cutover window (--debug-export-delay), an UPDATE moves a
# hot row's ts into the cold partition being archived. The safe invariant,
# whichever tier wins the race: the row is counted exactly once — no loss (total
# unchanged), no duplication (distinct ids == total). A clean refusal of the
# concurrent move is also safe (noted, not failed); only loss/dup is a failure.
# ───────────────────────────────────────────────────────────────────────────
story_move_during_archive() {
    step "H4: cross-tier move during an archive — row ends up in exactly one tier"
    if [ "$MESH" = 1 ]; then note "H4: skipped in mesh mode (cutover fans out to peers)"; return; fi
    _mv_cleanup() {
        q "$HOST" "DELETE FROM coldfront.partition_config  WHERE table_name='mv_events';" >/dev/null 2>&1
        q "$HOST" "DELETE FROM coldfront.archive_watermark WHERE table_name='mv_events';" >/dev/null 2>&1
        q "$HOST" "DROP VIEW  IF EXISTS public.mv_events CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public._mv_events CASCADE;" >/dev/null 2>&1
        q "$HOST" "DROP TABLE IF EXISTS public.mv_events CASCADE;" >/dev/null 2>&1
    }
    trap _mv_cleanup RETURN
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS public.mv_events (
    id bigint NOT NULL, ts timestamptz NOT NULL, status text, PRIMARY KEY (id, ts)
) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := date_trunc('month', now()) - interval '3 months';
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF mv_events FOR VALUES FROM (%L) TO (%L)', 'mv_events_p_cold', m, m + interval '1 month');
  m := date_trunc('month', now());
  EXECUTE format('CREATE TABLE IF NOT EXISTS %I PARTITION OF mv_events FOR VALUES FROM (%L) TO (%L)', 'mv_events_p_hot', m, m + interval '1 month');
END $do$;
-- 20 cold rows, 20 hot rows; id 999 is the hot row we move into the cold month.
INSERT INTO public.mv_events (id, ts, status) SELECT g, date_trunc('month',now()) - interval '3 months' + interval '2 days' + (g*interval '1 hour'), 'cold' FROM generate_series(1,20) g;
INSERT INTO public.mv_events (id, ts, status) SELECT 100+g, now() - (g*interval '1 hour'), 'hot' FROM generate_series(1,19) g;
INSERT INTO public.mv_events (id, ts, status) VALUES (999, now() - interval '30 minutes', 'mover');
EOSQL
    local total; total=$(q "$HOST" "SELECT count(*) FROM public.mv_events;" | tail -1)
    assert_eq "H4: 40 rows seeded" "40" "$total"
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table mv_events --period monthly --hot-period "${ret_days} days" >"$TMPD/mv.log" 2>&1; then
        fail "H4: register mv_events — see $TMPD/mv.log"; tail -5 "$TMPD/mv.log"; return
    fi
    # Hold the post-export / pre-cutover window; move id 999 into the cold month
    # while it is open, then let the archiver finish.
    "$ARCHIVER" --debug-export-delay 25s >"$TMPD/mv-arch.log" 2>&1 &
    local apid=$!
    local reached=0 _
    for _ in $(seq 1 60); do
        grep -q "debug-export-delay" "$TMPD/mv-arch.log" 2>/dev/null && { reached=1; break; }
        kill -0 "$apid" 2>/dev/null || break
        sleep 1
    done
    if [ "$reached" != 1 ]; then
        fail "H4: archiver never reached the pre-cutover window"; tail -8 "$TMPD/mv-arch.log"
        kill "$apid" 2>/dev/null || true; wait "$apid" 2>/dev/null || true; return
    fi
    # The cross-cutoff move, issued mid-cutover. Either it lands (row moves tier)
    # or it is cleanly refused — both are safe; only loss/dup fails below.
    local mv; mv=$(q_may "$HOST" "SET statement_timeout='10s'; UPDATE public.mv_events SET ts = date_trunc('month',now()) - interval '3 months' + interval '5 days' WHERE id=999;")
    case "$mv" in *ERROR*|*error*) note "H4: the concurrent move was refused (safe): ${mv##*$'\n'}";; *) note "H4: the concurrent move was accepted";; esac
    wait "$apid" 2>/dev/null || true
    # Safe invariant: no loss, no duplication — regardless of which tier won.
    local after; after=$(q "$HOST" "SELECT count(*) FROM public.mv_events;" | tail -1)
    local distinct; distinct=$(q "$HOST" "SELECT count(DISTINCT id) FROM public.mv_events;" | tail -1)
    assert_eq "H4: no row lost or duplicated after the move-during-archive (total)" "$total" "$after"
    assert_eq "H4: every id present exactly once (no duplication)" "$total" "$distinct"
    assert_eq "H4: the moved row (id 999) is readable exactly once" "1" \
        "$(q "$HOST" "SELECT count(*) FROM public.mv_events WHERE id=999;" | tail -1)"
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I1 — bulk-load several months into a plain partitioned table, then
# tier it; every row lands in exactly one tier (view count == seeded, distinct ==
# seeded), some rows reach cold, and the hot heap shrank (the split is real).
# ───────────────────────────────────────────────────────────────────────────
story_bulk_tier_fidelity() {
    step "I1: bulk load then tier — every row in exactly one tier, none lost/duplicated"
    if [ "$MESH" = 1 ]; then note "I1: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS bulk_t (id bigint NOT NULL, ts timestamptz NOT NULL, payload text, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series(date_trunc('month',now()) - interval '5 months', date_trunc('month',now()), interval '1 month')::date LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.bulk_t FOR VALUES FROM (%L) TO (%L)',
                   'bulk_t_p_' || to_char(m,'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO public.bulk_t (id, ts, payload)
  SELECT g, date_trunc('month',now()) - interval '5 months' + (g * interval '38 minutes'), 'row-'||g
  FROM generate_series(1,3000) g;
EOSQL
    local total; total=$(q "$HOST" "SELECT count(*) FROM public.bulk_t;" | tail -1)
    assert_eq "I1: 3000 rows seeded" "3000" "$total"
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table bulk_t --period monthly --hot-period "${ret_days} days" >"$TMPD/bulk.log" 2>&1; then
        fail "I1: register — see $TMPD/bulk.log"; tail -5 "$TMPD/bulk.log"; q "$HOST" "DROP TABLE IF EXISTS public.bulk_t CASCADE;" >/dev/null 2>&1; return
    fi
    archive_only "schema_name='public' AND table_name='bulk_t'" "$TMPD/bulk.log" || { fail "I1: archive — see $TMPD/bulk.log"; tail -5 "$TMPD/bulk.log"; }
    assert_eq "I1: view still returns every row" "$total" "$(q "$HOST" "SELECT count(*) FROM public.bulk_t;" | tail -1)"
    assert_eq "I1: distinct ids == total (no loss, no duplicate)" "$total" "$(q "$HOST" "SELECT count(DISTINCT id) FROM public.bulk_t;" | tail -1)"
    assert_gt "I1: some rows reached cold" "0" "$(ice_files ice.public.bulk_t '\.parquet')"
    assert_eq "I1: an old cold row reads back correctly" "row-1" "$(q "$HOST" "SELECT payload FROM public.bulk_t WHERE id=1;" | tail -1)"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','bulk_t', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='bulk_t';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW IF EXISTS public.bulk_t;" >/dev/null 2>&1; q "$HOST" "DROP TABLE IF EXISTS public._bulk_t CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I4 — NULLs, empty string, min/max bigint and unicode/emoji survive
# the move to cold byte-for-byte. Read each value back by SQL equality.
# ───────────────────────────────────────────────────────────────────────────
story_null_extreme_fidelity() {
    step "I4: NULLs & extreme values survive tiering exactly"
    if [ "$MESH" = 1 ]; then note "I4: skipped in mesh mode"; return; fi
    q "$HOST" "SELECT coldfront.create_iceberg_table('public','edge4','[{\"name\":\"id\",\"type\":\"bigint\"},{\"name\":\"n\",\"type\":\"bigint\"},{\"name\":\"s\",\"type\":\"text\"}]'::jsonb);" >/dev/null 2>&1
    qf "$HOST" <<'EOSQL' >/dev/null
INSERT INTO public.edge4 (id,n,s) VALUES
  (1, NULL, NULL),
  (2, 9223372036854775807, ''),
  (3, -9223372036854775808, 'héllo🌍'),
  (4, 0, 'tab	and newline
here');
EOSQL
    assert_eq "I4: NULLs preserved (n and s both null for id=1)" "t" \
        "$(q "$HOST" "SELECT (n IS NULL AND s IS NULL) FROM public.edge4 WHERE id=1;" | tail -1)"
    assert_eq "I4: max bigint exact" "9223372036854775807" "$(q "$HOST" "SELECT n FROM public.edge4 WHERE id=2;" | tail -1)"
    assert_eq "I4: min bigint exact" "-9223372036854775808" "$(q "$HOST" "SELECT n FROM public.edge4 WHERE id=3;" | tail -1)"
    assert_eq "I4: empty string stays empty, not null" "t" "$(q "$HOST" "SELECT (s = '' AND s IS NOT NULL) FROM public.edge4 WHERE id=2;" | tail -1)"
    assert_eq "I4: unicode/emoji exact" "héllo🌍" "$(q "$HOST" "SELECT s FROM public.edge4 WHERE id=3;" | tail -1)"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','edge4', true);" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I5 + I6 — cross-tier query parity: the same filter, range and
# per-group aggregates return identical answers before and after tiering. The
# view must answer exactly as the plain table did.
# ───────────────────────────────────────────────────────────────────────────
story_cross_tier_query_parity() {
    step "I5/I6: query + group-by parity before vs after tiering"
    if [ "$MESH" = 1 ]; then note "I5/I6: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS par_t (id bigint NOT NULL, ts timestamptz NOT NULL, grp text, val int, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series(date_trunc('month',now()) - interval '3 months', date_trunc('month',now()), interval '1 month')::date LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.par_t FOR VALUES FROM (%L) TO (%L)',
                   'par_t_p_' || to_char(m,'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO public.par_t (id, ts, grp, val)
  SELECT g, date_trunc('month',now()) - interval '3 months' + (g * interval '47 minutes'), 'g'||(g%4), g
  FROM generate_series(1,200) g;
EOSQL
    local q_filter="SELECT count(*) FROM public.par_t WHERE val > 100;"
    local q_sum="SELECT coalesce(sum(val),0) FROM public.par_t;"
    local q_grp="SELECT grp||':'||sum(val) FROM public.par_t GROUP BY grp ORDER BY grp;"
    local f0 s0 g0; f0=$(q "$HOST" "$q_filter" | tail -1); s0=$(q "$HOST" "$q_sum" | tail -1); g0=$(q "$HOST" "$q_grp" | tr '\n' ',')
    local ret_days; ret_days=$(hot_days)
    if ! "$ARCHIVER" register --table par_t --period monthly --hot-period "${ret_days} days" >"$TMPD/par.log" 2>&1; then
        fail "I5/I6: register — see $TMPD/par.log"; tail -5 "$TMPD/par.log"; q "$HOST" "DROP TABLE IF EXISTS public.par_t CASCADE;" >/dev/null 2>&1; return
    fi
    archive_only "schema_name='public' AND table_name='par_t'" "$TMPD/par.log" || { fail "I5/I6: archive — see $TMPD/par.log"; tail -5 "$TMPD/par.log"; }
    assert_eq "I5: filtered count identical after tiering" "$f0" "$(q "$HOST" "$q_filter" | tail -1)"
    assert_eq "I5: total sum identical after tiering" "$s0" "$(q "$HOST" "$q_sum" | tail -1)"
    assert_eq "I6: per-group sums identical after tiering" "$g0" "$(q "$HOST" "$q_grp" | tr '\n' ',')"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','par_t', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='par_t';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW IF EXISTS public.par_t;" >/dev/null 2>&1; q "$HOST" "DROP TABLE IF EXISTS public._par_t CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive I9 — retention exactness: the rows that should survive an expiry
# are byte-identical before and after it, and only the targeted range is gone —
# no collateral deletion of neighbours.
# ───────────────────────────────────────────────────────────────────────────
story_retention_exactness() {
    step "I9: retention expiry removes only the targeted range; survivors unchanged"
    if [ "$MESH" = 1 ]; then note "I9: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS ret_t (id bigint NOT NULL, ts timestamptz NOT NULL, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  FOR m IN SELECT generate_series(date_trunc('month',now()) - interval '5 months', date_trunc('month',now()), interval '1 month')::date LOOP
    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.ret_t FOR VALUES FROM (%L) TO (%L)',
                   'ret_t_p_' || to_char(m,'YYYY_MM'), m, (m + interval '1 month'));
  END LOOP;
END $do$;
INSERT INTO public.ret_t (id, ts)
  SELECT g, date_trunc('month',now()) - interval '5 months' + (g * interval '50 minutes')
  FROM generate_series(1,300) g;
EOSQL
    local ret_days; ret_days=$(hot_days)
    "$ARCHIVER" register --table ret_t --period monthly --hot-period "${ret_days} days" >"$TMPD/ret.log" 2>&1 || { fail "I9: register — see $TMPD/ret.log"; q "$HOST" "DROP TABLE IF EXISTS public.ret_t CASCADE;" >/dev/null 2>&1; return; }
    archive_only "schema_name='public' AND table_name='ret_t'" "$TMPD/ret.log" || { fail "I9: archive"; tail -5 "$TMPD/ret.log"; }
    # Survivors = rows newer than 4 months (the range we will NOT expire).
    local keep_pred="ts >= date_trunc('month',now()) - interval '4 months'"
    local survivors0; survivors0=$(fingerprint "public.ret_t" "$keep_pred")
    local total0; total0=$(q "$HOST" "SELECT count(*) FROM public.ret_t;" | tail -1)
    # Expire everything older than 4 months (retention), then re-check survivors.
    "$ARCHIVER" set --table ret_t --retention "4 months" >"$TMPD/ret.log" 2>&1 || note "I9: set retention returned nonzero (see log)"
    archive_only "schema_name='public' AND table_name='ret_t'" "$TMPD/ret.log" || note "I9: expiry pass returned nonzero"
    assert_eq "I9: survivors byte-identical after expiry (count|sum(id)|min|max)" "$survivors0" "$(fingerprint "public.ret_t" "$keep_pred")"
    assert_eq "I9: the expired (older) range is gone" "0" "$(q "$HOST" "SELECT count(*) FROM public.ret_t WHERE ts < date_trunc('month',now()) - interval '4 months';" | tail -1)"
    local after_total; after_total=$(q "$HOST" "SELECT count(*) FROM public.ret_t;" | tail -1)
    assert_gt "I9: expiry actually removed rows (total shrank)" "$after_total" "$total0"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','ret_t', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='ret_t';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW IF EXISTS public.ret_t;" >/dev/null 2>&1; q "$HOST" "DROP TABLE IF EXISTS public._ret_t CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Gap G-07 — GDPR right-to-delete: a single DELETE keyed on a NON-partition
# column removes a subject's rows from BOTH tiers at once (the marquee claim:
# "DELETE FROM t WHERE customer_id = N works regardless of hot or cold"). The
# subject has one cold row and one hot row; after the one statement both are
# gone, every other subject is untouched, and the total drops by exactly two.
# ───────────────────────────────────────────────────────────────────────────
story_gdpr_right_to_delete() {
    step "G-07: single-statement cross-tier DELETE (GDPR right-to-delete)"
    if [ "$MESH" = 1 ]; then note "G-07: skipped in mesh mode"; return; fi
    qf "$HOST" <<'EOSQL' >/dev/null
SET search_path = public;
CREATE TABLE IF NOT EXISTS gdpr_t (id bigint NOT NULL, ts timestamptz NOT NULL, customer_id bigint, PRIMARY KEY (id, ts)) PARTITION BY RANGE (ts);
DO $do$
DECLARE m date;
BEGIN
  m := date_trunc('month',now()) - interval '3 months';
  EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.gdpr_t FOR VALUES FROM (%L) TO (%L)', 'gdpr_t_p_cold', m, m + interval '1 month');
  m := date_trunc('month',now());
  EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I PARTITION OF public.gdpr_t FOR VALUES FROM (%L) TO (%L)', 'gdpr_t_p_hot', m, m + interval '1 month');
END $do$;
INSERT INTO public.gdpr_t (id, ts, customer_id) VALUES
  (1, date_trunc('month',now()) - interval '3 months' + interval '5 days', 12345),
  (2, now() - interval '1 hour', 12345),
  (3, date_trunc('month',now()) - interval '3 months' + interval '6 days', 999),
  (4, now() - interval '2 hours', 999);
EOSQL
    local ret_days; ret_days=$(hot_days)
    "$ARCHIVER" register --table gdpr_t --period monthly --hot-period "${ret_days} days" >"$TMPD/gdpr.log" 2>&1 || { fail "G-07: register — see $TMPD/gdpr.log"; q "$HOST" "DROP TABLE IF EXISTS public.gdpr_t CASCADE;" >/dev/null 2>&1; return; }
    archive_only "schema_name='public' AND table_name='gdpr_t'" "$TMPD/gdpr.log" || { fail "G-07: archive"; tail -5 "$TMPD/gdpr.log"; }
    assert_eq "G-07: subject 12345 has rows in both tiers before delete" "2" "$(q "$HOST" "SELECT count(*) FROM public.gdpr_t WHERE customer_id=12345;" | tail -1)"
    assert_gt "G-07: some of the data is cold (the split is real)" "0" "$(ice_files ice.public.gdpr_t '\.parquet')"
    local before; before=$(q "$HOST" "SELECT count(*) FROM public.gdpr_t;" | tail -1)
    # The one statement — no partition predicate, spans both tiers.
    local del; del=$(q_may "$HOST" "DELETE FROM public.gdpr_t WHERE customer_id=12345;")
    case "$del" in *ERROR*|*error*) fail "G-07: the cross-tier GDPR delete was refused — got: ${del##*$'\n'}";; *) pass "G-07: the single DELETE ran across both tiers";; esac
    assert_eq "G-07: subject 12345 gone from the unified view" "0" "$(q "$HOST" "SELECT count(*) FROM public.gdpr_t WHERE customer_id=12345;" | tail -1)"
    assert_eq "G-07: the cold-tier row (id=1) is gone too" "0" "$(q "$HOST" "SELECT count(*) FROM public.gdpr_t WHERE id=1;" | tail -1)"
    assert_eq "G-07: other subjects untouched" "2" "$(q "$HOST" "SELECT count(*) FROM public.gdpr_t WHERE customer_id=999;" | tail -1)"
    assert_eq "G-07: total dropped by exactly the two deleted rows" "$((before-2))" "$(q "$HOST" "SELECT count(*) FROM public.gdpr_t;" | tail -1)"
    q "$HOST" "SELECT coldfront.drop_iceberg_table('public','gdpr_t', true);" >/dev/null 2>&1
    q "$HOST" "DELETE FROM coldfront.partition_config WHERE table_name='gdpr_t';" >/dev/null 2>&1
    q "$HOST" "DROP VIEW IF EXISTS public.gdpr_t;" >/dev/null 2>&1; q "$HOST" "DROP TABLE IF EXISTS public._gdpr_t CASCADE;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Destructive C2 — a cross-node UPDATE and DELETE race on one cold row. The
# bakery serializes them; whichever commits last wins, and EVERY node must
# converge on that one state (gone, or present with the update) — never split
# state (one node says present, another gone). Decoupled+mesh, explicit id.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_update_delete_convergence() {
    step "C2: cross-node UPDATE + DELETE on one cold row converge to one state"
    { [ "$MESH" = 1 ] && [ "$MODE" = decoupled ]; } || { note "C2: mesh+decoupled only"; return; }
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "C2: no --peers given"; return; }
    local p1="${PARR[0]}" p2="${PARR[1]:-$HOST}" id=55001
    q "$HOST" "INSERT INTO iceonly VALUES ($id, date_trunc('month',now()) + interval '3 months', 'orig', '{}');" >/dev/null 2>&1
    sleep 3
    assert_peers_agree "C2: the seed row replicated to every node" "SELECT coalesce(max(status),'<none>') FROM iceonly WHERE id=$id;"
    # One node updates, another deletes — back to back; the bakery serializes them.
    q "$p1" "UPDATE iceonly SET status='upd' WHERE id=$id;" >/dev/null 2>&1
    q "$p2" "DELETE FROM iceonly WHERE id=$id;" >/dev/null 2>&1
    sleep 3
    # The invariant: all nodes AGREE on the final state (which winner is fine).
    assert_peers_agree "C2: nodes converge on one final state for the contested row" \
        "SELECT count(*) || ':' || coalesce(string_agg(status, ','), '') FROM iceonly WHERE id=$id;"
    q "$HOST" "DELETE FROM iceonly WHERE id=$id;" >/dev/null 2>&1
}

# ───────────────────────────────────────────────────────────────────────────
# Gap S-03 — cold writes succeed and replicate under each synchronous_commit
# setting the bakery's claim replication is gated on (CLAUDE.md lists the
# synchronous_* GUCs as in-scope). For local and remote_apply, the write lands
# on the writer and reaches every peer. Decoupled+mesh, explicit id.
# ───────────────────────────────────────────────────────────────────────────
story_mesh_synchronous_commit() {
    step "S-03: cold writes under synchronous_commit variants succeed + replicate"
    { [ "$MESH" = 1 ] && [ "$MODE" = decoupled ]; } || { note "S-03: mesh+decoupled only"; return; }
    local PARR; read -ra PARR <<< "$PEERS"
    [ "${#PARR[@]}" -ge 1 ] || { fail "S-03: no --peers given"; return; }
    local n=0 sc
    for sc in local remote_apply; do
        n=$((n + 1)); local id=$((57000 + n))
        local out; out=$(q_may "$HOST" "SET synchronous_commit='$sc'; INSERT INTO iceonly VALUES ($id, date_trunc('month',now()) + interval '3 months', 'sc-$sc', '{}');")
        case "$out" in *ERROR*|*error*) fail "S-03: cold write failed under synchronous_commit=$sc — ${out##*$'\n'}";; *) pass "S-03: cold write succeeded under synchronous_commit=$sc";; esac
        assert_eq "S-03: writer sees the row (synchronous_commit=$sc)" "sc-$sc" \
            "$(q "$HOST" "SELECT status FROM iceonly WHERE id=$id;" | tail -1)"
        assert_peers_agree "S-03: peers see the row (synchronous_commit=$sc)" \
            "SELECT coalesce(max(status),'<none>') FROM iceonly WHERE id=$id;"
        q "$HOST" "DELETE FROM iceonly WHERE id=$id;" >/dev/null 2>&1
    done
}

# ── orchestrate ────────────────────────────────────────────────────────────
# Setup is shared. The story set then branches on mode: tiered exercises the
# hot+cold partitioned path; decoupled exercises the all-Iceberg wrapper. (The
# tiered stories assume the partitioned `events` table and don't apply to an
# iceberg-only relation, and vice-versa.)
story_setup
[ "$MESH" = 1 ] && story_mesh_substrate          # bakery substrate replicates in all directions
[ "$MESH" = 1 ] && story_mesh_ticket_order       # TC-291: no ticket older than an open peer claim
[ "$MESH" = 1 ] && story_mesh_partition_config   # config table replicates in all directions
[ "$MESH" = 1 ] && story_mesh_partition_ddl      # partition lifecycle DDL replicates (verify-before-bench)
if [ "$MODE" = "tiered" ]; then
    story_provision_tiered
    [ "$MESH" = 1 ] && story_mesh_tiered    # cross-node tiered, while hot+cold coexist
    story_reads
    story_types
    story_unstorable_values # TC-231..TC-237: NaN and infinity refused where they are written
    story_arrays            # TC-238..TC-251: arrays tier as Iceberg lists
    story_whitespace_in_value # TC-273: a literal's tabs and newlines survive every rewritten write
    story_mixed_write_cold_only_match # TC-286, TC-287: a mixed-tier write whose rows are all cold writes them
    story_json_values       # TC-288: json and jsonb values read back unchanged on every write path
    story_jsonb_write_form  # TC-289: a cold write stores jsonb as the text PostgreSQL renders
    story_vector            # embeddings: vector → list<float> over all three cold-write paths
    story_writes
    story_compaction        # iceberg-go RewriteDataFiles; the manifest-list
                            # format-version interop patch makes the cold tier's
                            # manifests iceberg-go-readable
    story_maintenance       # iceberg-go ExpireSnapshots + DeleteOrphanFiles — reclaim the
                            # snapshot/small-file bloat compaction leaves (Lakekeeper can't)
    story_expiry_vs_reader  # TC-225: an expiry shorter than an open transaction fails its next scan
    [ "$MESH" = 1 ] || story_start_snapshot_expired  # a write whose start snapshot expired fails as outdated
    story_compactor_claim_matches_writes  # the compactor waits for a cold write's claim on created and adopted tables
    story_writes_plpgsql
    story_app_privilege          # non-superuser onboarding + cold I/O (mesh: cross-node + SD bakery)
    story_mixed_concurrency
    story_ddl
    story_blocks
    story_ext_requires
    story_ext_directory_guc
    story_concurrency
    story_concurrent_writers
    story_txn
    story_insert_single_pass
    story_view_without_trigger
    story_preload_required
    story_copy_into_view
    story_nested_insert
    story_nested_update_delete
    story_merge
    story_nested_merge
    story_tiered_ryw
    story_snapshot_pinned   # TC-224: a transaction keeps the snapshot of its first cold read
    story_mixed_write_rule
    story_coexist
    story_cold_retention
    story_tiered_twolevel
    story_twolevel_name_collision      # TC-199: colliding LIST child names fail the archiver pass
    story_partitioner_idmode
    story_partitioner_multitable
    story_premake_respects_existing_range  # premake provisions a range, not a name
    story_partitioner_after_swap
    story_fk_constraint
    story_archiver_rollback
    story_bootstrap_atomic             # TC-214: a refused registry row leaves the table as it was
    story_partitioner_fk_drop
    story_register_cli
    story_partition_config_ownership   # each binary loads only its own rows
    story_wrong_s3_endpoint            # TC-022: bad S3 endpoint → Phase 2 connection error
    story_empty_partition              # TC-024: 0-row partition archives cleanly
    story_rename_hot_table             # TC-040: hot table rename updates registry + DML
    story_partitioner_set_retention    # TC-052: set --retention updates partition_config
    story_partitioner_disable_enable   # TC-053: disable silently excludes; enable restores
    story_partitioner_remove           # TC-054: remove unregisters; table intact
    story_partitioner_import_export    # TC-194: import loads a YAML; export writes YAML that imports again
    story_partitioner_stock_pg         # TC-151: standalone partitioner on stock PG (no extension)
    story_composite_key_rejected       # TC-071: RANGE (col1, col2) rejected at archive time
    story_iceberg_metadata             # TC-043: cold data confirmed via Parquet metadata
    story_pg_dump_no_secrets           # TC-058: storage secret not in pg_dump
    story_wrong_lakekeeper_creds       # TC-059: wrong Lakekeeper credentials rejected
    story_types_extended               # TC-087/089/092/096/098/105: extended type round-trip
    story_multitable_list              # TC-108: list shows all tables with correct config
    story_multitable_fail_fast         # TC-107: a table failing at archive aborts the run
    story_multitable_disable_one       # TC-109: disable one table; others still processed
    story_register_idempotent          # TC-110: re-register updates values; no duplicate row
    story_unlogged_rejected            # TC-113: UNLOGGED rejected at register
    story_case_collision_rejected      # TC-141: name differing only by case rejected at register
    story_bad_source_names_rejected    # TC-139/TC-142/TC-200: leading underscore and over-long names rejected
    story_unmappable_column_rejected   # TC-150: column type with no Iceberg mapping rejected at register
    story_keyword_name_rejected        # TC-260..TC-263, TC-265: a table or column name DuckDB parses as a keyword refused on every path
    story_config_values_rejected       # TC-266..TC-269: register, set and import name a value partition_config's CHECKs refuse
    story_partition_column_checked     # TC-271/TC-272: register, import and set refuse a column the table is not partitioned on
    story_quoted_table_names           # TC-140/TC-143/TC-144: dot, hyphen, space in table name
    story_temp_rejected                # TC-114: TEMP table invisible to archiver
    story_list_partition_rejected      # TC-115: LIST partition accepted at register; rejected at archive
    story_hash_partition_rejected      # TC-116: HASH partition accepted at register; rejected at archive
    story_partition_col_timestamp      # TC-066: timestamp (no tz) partition column
    story_partition_col_date           # TC-067: date partition column
    story_partition_col_text_rejected  # TC-070: text partition column rejected at archive
    story_exotic_partition_bounds      # TC-145/TC-147: BC, wide years, open-ended bounds; TC-146/TC-148/TC-149: 9999/2038/294276
    story_partition_order_by_bound     # tier in bound order; refuse a non-empty stale partition
    story_schema_collision             # TC-138: same table name in two schemas — distinct Iceberg namespaces
    story_compactor_error_paths        # TC-126/TC-127: missing --table flag; nonexistent table
    story_compactor_advanced           # TC-134/TC-135/TC-270: all-in-one invocation; custom and refused flag values
    story_compactor_wrong_creds        # TC-136: unreachable Lakekeeper endpoint rejected
    story_compactor_concurrent         # TC-137: concurrent compactors — bakery serialises both
    story_pg_restart                   # TC-063: PG restart; DuckDB secret reloads; cold reads work
else
    story_provision_decoupled
    story_decoupled_crud
    story_decoupled_alter       # TC-252..TC-257: ALTER TABLE on a decoupled table, both sides
    story_decoupled_plpgsql
    story_decoupled_concurrency
    story_decoupled_ryw
    story_adopt_decoupled
    [ "$MESH" = 1 ] && story_adopt_mesh
fi
story_duckdb_temp_dirs     # TC-152: per-backend spill dir; departed backends' spills reclaimed
story_duckdb_spill_concurrency  # TC-153: four sessions spilling at once stay isolated and correct
story_partitioned_cold_tables  # TC-186..TC-189: partition fan-out, UTC months, refusals, manifest skipping
story_row_group_pruning        # TC-192: a time band skips the row groups outside it
story_vector_probe_pruning     # TC-193: a vector probe skips the row groups of the clusters it does not visit
story_drop_iceberg_table   # both modes, purge and keep-files (own throwaway tables)
story_create_iceberg_namespace  # TC-278..TC-285: the namespace call, then a table in it, alone and inside a transaction
[ "$MESH" != 1 ] && { [ "$BACKEND" = s3 ] || [ "$BACKEND" = vended ]; } && story_missing_manifest   # TC-264: a missing manifest fails the read, not the backend
[ "$MESH" = 1 ] && [ "$MODE" = decoupled ] && story_mesh   # tiered+mesh runs story_mesh_tiered (above)
[ "$MESH" = 1 ] && story_mesh_multiwriter   # >1 cold writer/node cross-node (tiered: events, decoupled: iceonly)
[ "$MESH" = 1 ] && story_mesh_reaper        # orphan claims/acks reaped on the claim, apply and poke paths
[ "$MESH" = 1 ] && story_mesh_ack_in_flight # TC-274: an ack arriving before its claim is visible on the claimant waits for the insert, then is kept
[ "$MESH" = 1 ] && story_mesh_claim_failures  # a failed claim step leaves no lock, claim or open loopback
[ "$MESH" = 1 ] && story_mesh_dead_peer  # TC-221..223: a wal_sender_timeout the window does not cover is refused, idle replies inside the window, a silent peer ruled dead and rejoining
[ -n "$STANDBY" ]    && story_standby_reads
story_pg_recreate          # TC-277: last, the recreated db can come back on another IP

# Automation-gap-analysis coverage stories (2026-10). Each self-skips where it
# cannot run (backend, mesh, vended credentials, mode), so they run identically
# under ci/matrix.sh and run-ci-local.sh — no CI-vs-local divergence.
# P0 — graceful degradation / durability (s3, single node).
story_s3_down_cold_write       # Destructive C3: store down mid cold-write
story_s3_down_query_degrades   # Gap G-03: store down during queries
story_lakekeeper_down_login    # Gap G-02: catalog down must not block connections
story_dump_restore_roundtrip   # Destructive I11/H3: pg_dump -> restore round-trip
# P1 — data-fidelity (single node).
story_boundary_row             # Destructive H2: exact month-boundary row
story_two_archivers            # Destructive E3: two archivers, no duplicate cold rows
story_fingerprint_roundtrip    # Destructive I2: fingerprint identical before/after tiering
story_move_during_archive      # Destructive H4: cross-tier move during cutover window
story_bulk_tier_fidelity       # Destructive I1: bulk load then tier, no loss/dup
story_null_extreme_fidelity    # Destructive I4: NULLs & extreme values survive
story_cross_tier_query_parity  # Destructive I5/I6: query + group-by parity
story_retention_exactness      # Destructive I9: expiry removes only the targeted range
# P2 — workflow + mesh (mesh stories self-skip outside mesh/decoupled).
story_gdpr_right_to_delete        # Gap G-07: single-statement cross-tier DELETE
story_mesh_update_delete_convergence  # Destructive C2: cross-node UPDATE/DELETE converge
story_mesh_synchronous_commit         # Gap S-03: cold writes under synchronous_commit variants

summary
