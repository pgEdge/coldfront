#!/bin/bash
# ci/upgrade.sh — the documented Docker upgrade, from the latest release to this
# checkout. Starts the release's stack from its own docker-compose.yml, as its
# installation guide does, with a decoupled table and a PostgreSQL table, then
# runs the steps of "Upgrading a Docker Installation" (docs/installation.md)
# from this checkout and checks that the database, the cold rows, ColdFront's
# DuckDB extensions and both PostgreSQL extensions came through. Run once, on
# PostgreSQL 18, by the full matrix (ci/matrix.sh --full).
#
# Usage: ci/upgrade.sh [--pg 16|17|18]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=ci/lib.sh
source "$SCRIPT_DIR/lib.sh"
cd "$ROOT" || exit 1

PG=18
while [ $# -gt 0 ]; do case "$1" in
  --pg) PG="$2"; shift 2;;
  *) echo "usage: $0 [--pg 16|17|18]"; exit 2;;
esac; done

# One project for both checkouts, as one checkout directory would have, and
# loopback ports Docker picks, so the run collides with no other stack.
export PG_MAJOR="$PG" COMPOSE_PROJECT_NAME=cfupgrade
export COLDFRONT_PG_PORT=127.0.0.1: COLDFRONT_LK_PORT=127.0.0.1: COLDFRONT_S3_PORT=127.0.0.1:
dc() { docker compose --profile local-store "$@"; }
sql() { dc exec -T db psql -X -tA -U coldfront -d coldfront "$@"; }
# healthy <dir> <service>: wait up to three minutes for the service's healthcheck.
healthy() {
    for _ in $(seq 1 90); do
        (cd "$1" && dc ps "$2") | grep '(healthy)' >/dev/null && return 0
        sleep 2
    done
    return 1
}
# down <what>: report a stack that did not come up, with what to read, and stop.
down() {
    fail "$1"
    dc ps --all
    dc logs --no-color --tail 40 db
    exit 1
}

rel="$(latest_release)" || { fail "no vX.Y.Z release tag, locally or on origin"; exit 1; }
OLD="$(mktemp -d)/release"
cleanup() {
    dc down -v >/dev/null 2>&1
    git worktree remove --force "$OLD" >/dev/null 2>&1
}
trap cleanup EXIT
cleanup
git worktree add -q --detach "$OLD" "$rel" || { fail "worktree at $rel"; exit 1; }

step "upgrade: $rel's stack, from its own docker-compose.yml"
if ! (cd "$OLD" && COLDFRONT_BASE="ghcr.io/pgedge/coldfront-duckdb-base:pg$PG-$rel" \
        timeout 1800 docker compose --profile local-store up -d --build) >/dev/null 2>&1 \
   || ! healthy "$OLD" lakekeeper || ! healthy "$OLD" db; then
    (cd "$OLD" && down "$rel's stack did not come up")
    exit 1
fi
lk="http://$(cd "$OLD" && dc port lakekeeper 8181)"
curl -sf -X POST "$lk/management/v1/bootstrap" -H 'Content-Type: application/json' \
    -d '{"accept-terms-of-use":true}' >/dev/null
wid=$(curl -s -X POST "$lk/management/v1/warehouse" -H 'Content-Type: application/json' -d '{
        "warehouse-name":"wh",
        "storage-profile":{"type":"s3","bucket":"iceberg","region":"us-east-1",
          "endpoint":"http://seaweedfs:8333","path-style-access":true,
          "flavor":"s3-compat","sts-enabled":false,"remote-signing-enabled":false},
        "storage-credential":{"type":"s3","credential-type":"access-key",
          "aws-access-key-id":"admin","aws-secret-access-key":"adminsecret"}}' \
      | grep -oE '"warehouse-id":"[^"]+"' | cut -d'"' -f4)
curl -sf -X POST "$lk/catalog/v1/$wid/namespaces" -H 'Content-Type: application/json' \
    -d '{"namespace":["public"]}' >/dev/null
assert_eq "upgrade: $rel wrote a cold row and a PostgreSQL table" "1|2" "$(cd "$OLD" && sql <<'SQL' | tail -1
CREATE EXTENSION IF NOT EXISTS pg_duckdb;
CREATE EXTENSION IF NOT EXISTS coldfront;
SELECT coldfront.set_storage_secret('admin', 'adminsecret', 'seaweedfs:8333');
SELECT coldfront.create_iceberg_table('public', 'events',
  '[{"name":"id","type":"bigint"},{"name":"ts","type":"timestamptz"},{"name":"note","type":"text"}]'::jsonb,
  '{month(ts)}');
INSERT INTO events VALUES (1, now(), 'hello');
CREATE TABLE plain_pg (id int, v text);
INSERT INTO plain_pg VALUES (1, 'kept'), (2, 'kept');
SELECT (SELECT count(*) FROM events) || '|' || (SELECT count(*) FROM plain_pg);
SQL
)"

step "upgrade: the steps of \"Upgrading a Docker Installation\", to this checkout"
dc stop db >/dev/null 2>&1
OLD_DB=$(dc ps --all --quiet db)
require_base "$PG" || exit 1
if ! timeout 1800 docker compose --profile local-store build db >/dev/null 2>&1; then fail "build the app image"; exit 1; fi
docker cp "$OLD_DB:/var/lib/pgsql/$PG_MAJOR/data" - |
  dc run --rm --no-deps -T --user root --entrypoint tar db \
    -x -C "/var/lib/pgsql/$PG_MAJOR"
assert_eq "upgrade: the database copied into the pgdata volume" "0 0" "${PIPESTATUS[*]}"
if ! timeout 600 docker compose --profile local-store up -d || ! healthy "$ROOT" db; then
    down "the upgraded stack did not come up"
fi
sql -c "ALTER EXTENSION pg_duckdb UPDATE" -c "ALTER EXTENSION coldfront UPDATE" >/dev/null

assert_eq "upgrade: both extensions are at the versions this checkout installs" "t|t" \
    "$(sql -c "SELECT bool_and(e.extversion = a.default_version) FROM pg_extension e JOIN pg_available_extensions a ON a.name = e.extname WHERE e.extname = 'pg_duckdb'" | tail -1)|$(sql -c "SELECT bool_and(e.extversion = a.default_version) FROM pg_extension e JOIN pg_available_extensions a ON a.name = e.extname WHERE e.extname = 'coldfront'" | tail -1)"
assert_eq "upgrade: the PostgreSQL table kept its rows" "kept,kept" \
    "$(sql -c "SELECT string_agg(v, ',' ORDER BY id) FROM plain_pg;")"
# The store restarts with the stack, so the first cold read can find it still
# coming up.
cold=""
for _ in $(seq 1 15); do
    cold=$(sql -c "SELECT count(*) FROM events;" 2>/dev/null | tail -1)
    [ "$cold" = 1 ] && break
    sleep 2
done
assert_eq "upgrade: the cold row reads back" "1" "$cold"
assert_eq "upgrade: a cold INSERT, and one that reads a data-modifying WITH entry, write" "hello,after,moved" \
    "$(sql <<'SQL' | tail -1
INSERT INTO events VALUES (2, now(), 'after');
CREATE TABLE stage (id bigint);
INSERT INTO stage VALUES (3);
WITH gone AS (DELETE FROM stage RETURNING id) INSERT INTO events (id, ts, note) SELECT id, now(), 'moved' FROM gone;
SELECT string_agg(note, ',' ORDER BY id) FROM events;
SQL
)"
assert_eq "upgrade: the server loaded this image's duckdb-iceberg" "same" \
    "$(dc exec -T db sh -c 'a=$(sha256sum < "$PGDATA/pg_duckdb/extensions/$COLDFRONT_DUCKDB_VERSION/$COLDFRONT_DUCKDB_PLATFORM/iceberg.duckdb_extension") && b=$(sha256sum < /opt/coldfront/iceberg/iceberg.duckdb_extension) && [ "$a" = "$b" ] && echo same')"

summary
