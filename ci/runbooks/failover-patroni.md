# Failover & promotion — delegated to Patroni

ColdFront does **not** automate failover, promotion, or (for mesh nodes) Spock
re-integration. That is the job of an operational HA layer — **Patroni** — and
it is deliberately out of scope for the ColdFront test matrix. The matrix
verifies only that a **physical standby serves reads correctly**
(`ci/probe-standby.sh` is the risk gate; the `*·standby` cells exercise it in
the journey). What happens *after* Patroni promotes a replica is a Patroni
concern, and no promotion tests are built.

This runbook records the one requirement ColdFront places on the HA layer, the
callbacks a Patroni node needs with static credentials, and two limitations
operators must account for.

## The one requirement: coldfront GUCs in `postgresql.conf`, not `ALTER SYSTEM`

Everything a promoted node needs to serve cold reads/writes must survive a base
backup and a promotion:

- **`coldfront.warehouse`, `coldfront.lakekeeper_endpoint`,
  `coldfront.local_pg_dsn`** (and, on mesh nodes, `coldfront.loopback_dsn`)
  belong in `postgresql.conf` — the ColdFront image entrypoint writes them
  there. They then ride a `pg_basebackup` to every replica and remain in force
  after promotion. Avoid `ALTER SYSTEM` for these: it works
  (`postgresql.auto.conf` also rides a base backup) but splitting config across
  two files is how nodes drift.
- **The cold-tier S3 secret** is a row in the `coldfront.storage_secret` table
  (set once via `coldfront.set_storage_secret`). The row lives in the catalog,
  so it is **physically replicated** to every standby. With static credentials,
  DuckDB takes the credential from its persistent secret, not from the row. The
  persistent secret is a file under the OS user's home directory outside
  PGDATA, and DuckDB loads it when a session starts its DuckDB instance. Only
  `coldfront.materialize_storage_secret()` and the row's `INSERT`/`UPDATE`
  trigger write that file, on the node where they run, so neither physical
  replication nor promotion writes it.
- **The coldfront catalog** (`coldfront.tiered_views`,
  `coldfront.archive_watermark`, `coldfront.storage_secret`) is ordinary table
  data → physically replicated, byte-identical (same OIDs) on every replica.

Vanilla cold writes serialise on a node-local advisory lock, so a freshly
promoted single node needs no coordination state to begin accepting writes.

## Writing the DuckDB Secret on a Patroni Node

With static credentials, a node needs the secret file before its sessions read
cold data, and a promotion keeps whatever file the replica has. The ColdFront
image runs `coldfront-materialize-secret.sh` at each start, but Patroni starts
PostgreSQL itself, so the image's entrypoint never runs on a Patroni node. Run
the same script as a Patroni callback instead:

```yaml
postgresql:
  callbacks:
    on_start: env PGUSER=coldfront PGDATABASE=coldfront /usr/local/bin/coldfront-materialize-secret.sh
    on_role_change: env PGUSER=coldfront PGDATABASE=coldfront /usr/local/bin/coldfront-materialize-secret.sh
```

Patroni fires `on_start` when it starts PostgreSQL in the same role, and
`on_role_change` when it starts PostgreSQL in a new role or promotes it, so the
two callbacks together run the script on every start. Patroni also kills a
callback that is still running when the next one fires, so the
`on_role_change` run on a promotion replaces an `on_start` run that the
promotion cut short. The script waits until the server accepts
connections, writes the file from the row, and ignores the arguments Patroni
passes. It connects through the libpq environment (`PGHOST`, `PGUSER`,
`PGDATABASE`), so name a superuser and the database that holds the coldfront
extension, as the example does. Outside the ColdFront image, install the script
from [`docker/coldfront-materialize-secret.sh`](../../docker/coldfront-materialize-secret.sh).

Because the script runs only when Patroni starts or promotes PostgreSQL, run
`SELECT coldfront.materialize_storage_secret();` on each replica after the
`coldfront.storage_secret` row changes on the primary; for a switch to vended
credentials, the function also removes the old file. A session reads the
secret file when its first DuckDB query starts its DuckDB instance, so a
session whose instance started before the file was written or replaced keeps
the credential it loaded, or none, until it reconnects.

## Limitation 1 — Iceberg reads on a replica are snapshot-consistent, not linearizable

A hot standby's cold reads take whatever Iceberg snapshot Lakekeeper
points at when the query starts. While the **primary** archives new data or
commits cold writes, a replica's in-flight read does not observe the concurrent
commit — it sees the snapshot resolved at query start. This is ordinary Iceberg
snapshot isolation, not a ColdFront bug, but operators serving reads from
replicas should know cold-tier reads are **snapshot-consistent, not
linearizable** with primary cold writes.

## Limitation 2 — split-brain cold writes during a network partition

The Ricart-Agrawala bakery that serialises mesh cold writes has a **dead-peer
escape**: if a peer is unreachable, a writer proceeds rather than block forever
(availability over a hard stall). During a genuine **network partition** both
sides can therefore each consider the other dead and **both write the same
Iceberg table** — a split-brain cold write the Iceberg commit layer will not
reconcile.

ColdFront cannot prevent this from inside a partition; the mitigation is
**Patroni fencing** — the losing side must be fenced (demoted/stopped) before
the winning side accepts writes, so only one partition ever holds the writer
role.
