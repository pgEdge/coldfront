# Compacting the Cold Tier

`cmd/compactor` keeps a cold-tier Iceberg table healthy: it compacts each
partition's small Parquet files into fewer large ones, applies the row deletes
that cold writes leave in position-delete files, expires old snapshots, and
removes orphan files. ColdFront's cold tier writes one Parquet file per
append and nothing else reclaims the resulting bloat, so without maintenance a
busy table accumulates tens of thousands of tiny files and an unbounded
snapshot history. The compactor is a standalone static binary built on
[apache/iceberg-go], separate from the archiver. Every operation that mutates a
table is serialized through the ColdFront bakery - the same claim cold writes
take - so it never conflicts (HTTP 409) with concurrent writers, on a single
node or across a Spock mesh. The compactor runs against a primary; against a
read-only standby, any run other than `--dry-run` fails at its first bakery
claim.

[apache/iceberg-go]: https://github.com/apache/iceberg-go

Build the compactor binary with `make compactor`, which vets, lints
(golangci-lint required), tests, and builds `./bin/compactor`:

```bash
make compactor
```

Run the compactor against the database server, naming the table to maintain:

```text
compactor --table <[schema.]name> [--dsn <dsn>] [flags]
```

A bare table name means the `public` schema; the schema is also the table's
Iceberg namespace.

The following table describes the flags that control which maintenance steps
run and how aggressively each reclaims:

| Flag | Default | Effect |
|---|---|---|
| `--target-size-mb N` | 512 | Sets the compaction target file size; files below 75% of it are rewritten. Without the flag, a table that sets `write.target-file-size-bytes` uses that size. The compactor refuses a value below 1. |
| `--expire-snapshots` | off | Expires old snapshots and, by default, deletes the files they alone pinned. |
| `--expire-older-than D` | 168h | With `--expire-snapshots`, expires snapshots older than D; lower the value to reclaim sooner, but keep it longer than any transaction that reads the table (see below). |
| `--expire-retain-last N` | 1 | With `--expire-snapshots`, always keeps at least the N most recent snapshots. |
| `--expire-keep-files` | off | With `--expire-snapshots`, expires metadata only and leaves the freed files for an `--orphans` pass. |
| `--orphans` | off | Deletes files under the table location that no retained snapshot references. |
| `--orphan-age D` | 72h | With `--orphans`, deletes only files older than D, which protects in-flight writes; the compactor refuses a value of 0 or less. |
| `--version` |  | Prints the version and exits. |
| `--dry-run` | off | Reports what each step would do and changes nothing; for snapshot expiry it stages the same expiry the real run commits and reports how many snapshots it would expire and keep. |

Compaction always runs (a no-op when there is no file to rewrite);
`--expire-snapshots` and `--orphans` are opt-in. Run the compactor after a cold
`UPDATE`, `DELETE` or `MERGE` that changes many rows, because the
position-delete files that the statement writes slow every query on the table
until a compaction rewrites the data files that the delete files name. The
[How It Works](#how-it-works) section lists the files that a compaction
rewrites. A typical maintenance pass looks like this:

```text
compactor --table events --expire-snapshots --orphans
```

The compactor connects the way psql does, from the libpq environment (`PGHOST`,
`PGDATABASE`, `PGUSER`, `PGPASSWORD`, `PGSERVICE`) or `--dsn`, and reads the
rest from that server: the catalog from the `coldfront.warehouse` and
`coldfront.lakekeeper_endpoint` settings and the cold-store credential from the
`coldfront.storage_secret` row, the same configuration every cold write uses.
It needs no file. A vended row gives it no credential, so Lakekeeper's vended
credentials are the only ones it sees. It runs where those addresses resolve,
which is wherever the database server itself reaches Lakekeeper and the store.

## Backends

The following table lists the backends a single binary serves, by the storage
secret the server holds (written by `set_storage_secret`, or by `import` from a
YAML's `s3:` or `azure:` stanza); configure at most one, and none for vended
credentials:

| Backend | Storage secret |
|---|---|
| S3-compatible (SeaweedFS, MinIO) | An `s3` secret with `endpoint`, `region`, the keys, `use_ssl` and `url_style`. |
| AWS S3 | An `s3` secret with `region` and the keys and no `endpoint`. |
| Google Cloud Storage | An `s3` secret with `endpoint` `storage.googleapis.com`, `use_ssl` on and HMAC keys (S3 interoperability). |
| Azure ADLS Gen2 | An `azure` secret whose connection string contains `AccountName` and `AccountKey` (shared key). |

## How It Works

The compactor loads the table from the Lakekeeper catalog and runs the
requested steps, each under a bakery claim on that table:

- Compaction rewrites data files below 75% of the target size, plus any file
  with five or more delete files, bin-packing them partition by partition into
  larger files under their partition and preserving every row (existing deletes
  are applied). A partition, and each bin within it, needs at least five such
  files, so a partition with fewer is left alone. Compaction also rewrites
  each data file that has deleted rows, whatever the size of the file and the
  number of files in its partition, and removes a position-delete file once
  the rewrite has applied the file to every data file it names. A delete file
  that does not record one data file of the table counts as naming every data
  file it applies to. A query reads all of a table's position-delete files,
  whichever partitions the query reads, so a delete file slows every query on
  the table until a compaction removes the file. When the table property
  `coldfront.sort-key` names a column, the compactor rewrites a whole
  partition in the order of that column. The compactor selects such a
  partition when the size rule or the five-delete-file rule selects one of its
  files. The compactor also selects the partition when the value ranges of its
  files, added together, cover the range of the partition at least twice. The
  compactor reads and sorts the partition one band of values at a time; the
  bands divide the range into equal parts, one for about every target size of
  the partition, so the rewrite needs memory for about one band rather than for
  the whole partition. The rewritten files have the target size and cover
  consecutive ranges of the column. The compactor does not rewrite such
  a partition for its deleted rows alone, so a data file keeps its delete files
  until a rule selects the partition. If the column does not exist, the
  compactor skips with a `NOT compacted` warning and the other steps still
  run. iceberg-go scopes each position-delete file to its own partition.
  duckdb-iceberg on DuckDB 1.5 writes no `referenced_data_file` for a delete
  file, so iceberg-go attaches it to every data file of its partition. The
  compactor reads the data file that a delete file names from the `file_path`
  bounds that duckdb-iceberg records for the delete file. duckdb-iceberg's
  DuckDB 2.0 line writes `referenced_data_file`, which ties each delete file to
  the one data file it names.
- Snapshot expiry is age-driven: it drops snapshots older than
  `--expire-older-than` (always keeping the current snapshot and at least
  `--expire-retain-last`) and, by default, deletes the data and manifest files
  only those snapshots referenced. This is what reclaims the small files a
  compaction supersedes - they stay pinned by the pre-compaction snapshot until
  it is expired.
  A transaction that has read the table keeps the snapshot of its first cold
  read until it ends, and expiry does not know about that transaction: if
  expiry removes the snapshot and deletes its files meanwhile, the
  transaction's next scan fails with the object store's not-found error, HTTP
  404 from an S3 store and BlobNotFound from Azure (a scan that already fetched
  the files answers from DuckDB's file cache instead). Keep
  `--expire-older-than` longer than the longest transaction that reads the
  table; the 168 h default does, and `0s` is for a table nothing is reading.
- Orphan removal deletes files under the table location that no retained
  snapshot references, which covers files left by an interrupted write or by
  `--expire-keep-files`. A cold write's data files are staged before its
  transaction commits and referenced by no snapshot until then, so the
  `--orphan-age` window is what keeps them: keep it longer than the longest
  transaction that writes the table. The 72 h default does.

Each mutating step holds the bakery claim across its catalog commit and
releases it when its PostgreSQL transaction commits, so its commit cannot
interleave with a cold write's commit to the same table. Snapshot maintenance
is the engine's job, not the catalog's: Lakekeeper does no Iceberg snapshot or
orphan maintenance.
