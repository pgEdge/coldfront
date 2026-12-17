# Changelog

All notable changes to pgEdge ColdFront will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/), and
this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- ColdFront runs on PostgreSQL 19, as an extension built from source and in
  the Docker images. The packages are built for PostgreSQL 16, 17, and 18.
- `ALTER TABLE ... ADD COLUMN` adds an array column to a tiered table.
- A cold `MERGE` runs more than one `UPDATE` or `DELETE` action.
- `cardinality()` works on an array in a read that DuckDB runs.
- The Docker stack keeps the database in a named volume, and the installation
  guide describes upgrading a package, bare-metal, or Docker installation.

### Changed

- The `coldfront` extension is at version 1.1. After an upgrade, run
  `ALTER EXTENSION pg_duckdb UPDATE` and then `ALTER EXTENSION coldfront
  UPDATE` in each database.
- A transaction reads a cold table as it was at the transaction's first read
  of that table, at every isolation level; a cold table that the transaction
  first reads later shows the commits made until that read.
- `ALTER COLUMN ... TYPE timestamp` on a `date` column of a cold table fails,
  because Iceberg format version 2 has no promotion from `date` to
  `timestamp`; the decoupled usage guide gives a replacement-column procedure.
- DuckDB writes the Parquet files of a table without a vector column with row
  groups of up to 128 MB, in place of 122,880 rows. A table with a clustered
  vector column has 2048-row groups in DuckDB's writes as in the compactor's.
- New data files of a table partitioned by month are written under
  `<column>_month=<YYYY-MM>/` directories.
- Every backend shares `duckdb.temporary_directory`; ColdFront creates no
  per-backend spill subdirectories.

## [1.0.0] - 2026-12-07

pgEdge ColdFront 1.0.0 is the first release of ColdFront for production use.
ColdFront keeps tables in PostgreSQL 16, 17, and 18. In its tiered and
decoupled modes, ColdFront keeps cold data in Apache Iceberg, as Parquet on
S3-compatible, Azure, or GCS storage. The application reads and writes both
tiers through the same SQL, with no application changes.

The release includes:

- tiered mode, which keeps recent data in native PostgreSQL partitions,
  archives older data to Iceberg on a watermark, and presents both tiers as a
  single view.
- decoupled mode, which stores a table entirely in Iceberg behind a PostgreSQL
  view and adopts tables that already exist in the Iceberg catalog.
- standalone partitioned mode, in which the `partitioner` creates upcoming
  PostgreSQL range partitions and drops partitions past retention, with no
  cold tier.
- horizontal scale-out of decoupled mode across Spock nodes that share one
  Lakekeeper catalog and one object store; the bakery protocol serializes
  the Iceberg commits, and a TLA+ model verifies the safety of the protocol.
- pgvector columns that tier like any other column, with clustering that
  narrows a nearest-neighbour search to the nearest clusters.
- vended credentials for AWS S3 and Azure ADLS Gen2, with which the database
  stores no object-store credential.
- the `compactor`, which merges the small Parquet files of the cold tier,
  expires old snapshots, and removes orphan files.
- packages for PostgreSQL 16, 17, and 18 in the pgEdge Enterprise Postgres
  repository.

The sections that follow list the changes since 1.0.0-beta4.

### Added

- `coldfront.create_iceberg_namespace()` creates the Iceberg namespace of a
  decoupled table's schema with one SQL call.

### Changed

- Without the Iceberg namespace of its schema,
  `coldfront.create_iceberg_table()` fails with the error
  `Schema with name "<schema>" does not exist` in place of HTTP 404.
- A read that DuckDB runs refuses an ordering of `jsonb` values, such as an
  `ORDER BY` or the `<` operator, with a hint that DuckDB sorts them by their
  text. It also refuses `=` on an array or a row that holds `jsonb`, and a
  `jsonb` operator or function that ColdFront does not translate, such as `||`
  or `jsonb_typeof`, with an error that names it; DuckDB ran `||` as a
  concatenation of the two documents' text. A read that PostgreSQL runs itself
  refuses none of these.
- A read that DuckDB runs compares a `jsonb` value only when the value is a
  column, a constant, a parameter, or a value that `->` or `#>` extracts from
  one of those. The read refuses the comparison of any other `jsonb` value,
  such as a `::jsonb` cast or the result of `jsonb_build_object`, because
  DuckDB keeps the keys of such an object in the order written. The read also
  refuses a `DISTINCT`, `GROUP BY`, `PARTITION BY`, `DISTINCT` aggregate or
  set operation whose `jsonb` key is not a stored column or a constant,
  because DuckDB groups by text and writes a value that it computes in
  another text than an equal stored document.
- On a read that DuckDB runs, `pg_typeof` names the type PostgreSQL resolved
  for its argument, as `text`, such as `character varying` where it named
  DuckDB's `varchar`.
- `coldfront.adopt_iceberg_table()` restores a JSON column as `json` and
  refuses a `jsonb` override in `p_types`, and an `ALTER TABLE` on an adopted
  table refuses a `jsonb` column, because ColdFront compares `jsonb` values as
  the text PostgreSQL writes and another engine may write an adopted table.
  `coldfront.tiered_views` has an `is_adopted` column that marks one.
- A cold `INSERT`, `UPDATE` or `MERGE` refuses a `jsonb` value that PostgreSQL
  did not render, such as the result of `jsonb_build_object`, `||`, `->` or a
  `::jsonb` cast of text, with an error that names the column. DuckDB stored
  such a value with its keys unsorted, its white space removed and its
  decimals at double precision, so the value compared and grouped as a
  different one. A constant, a parameter, a `jsonb` column, and a `CASE` or
  `COALESCE` that picks one of them are accepted.
- The condition of a cold `UPDATE`, `DELETE` or `MERGE`, and the source of a
  decoupled `INSERT`, compare `jsonb` values as a read that DuckDB runs does,
  and refuse an ordering of `jsonb` values, so a cold write changes the rows
  that a read with the same condition returns.
- `ALTER TABLE` refuses to change a column of a tiered or decoupled table to
  `jsonb`, because the cold rows keep the text they were written in.
- A top-level dual-tier `UPDATE` or `DELETE` reports its own command tag with
  the hot rows it changed (`UPDATE n`, `DELETE n`) and returns no result set.
  The statement reported `SELECT n` and returned the hot rows it changed.
- The compactor rewrites every data file that has deleted rows, whatever the
  size of the file, and removes a position-delete file once it has rewritten
  every data file that the delete file names. A partition with fewer than five
  small files kept the delete files of a cold `UPDATE`, `DELETE` or `MERGE`,
  and every query on the table read them. On a table with a
  `coldfront.sort-key` property, deleted rows count toward rewriting a whole
  partition. The dry run reports the files to rewrite out of the files
  scanned.
- The compactor's `--orphans` step refuses a table whose `gc.enabled` property
  is `false`, as `--expire-snapshots` does, because another table can
  reference the files under its location. ColdFront does not set the property.
- The compactor retries a compaction or expiry commit that the catalog
  rejects with HTTP 409 up to four times.
- Without `--target-size-mb`, the compactor writes files of the size that the
  table's `write.target-file-size-bytes` property sets, or 512 MiB when the
  table does not set the property, in place of 128 MiB.
- The compactor sorts only on an `integer` column. A table whose
  `coldfront.sort-key` property starts with a column of another type, such as
  `bigint`, is not compacted, and the compactor logs a `NOT compacted` warning
  that names the column.

### Fixed

- A `jsonb` column of a tiered or decoupled table reads as `jsonb`; it read as
  `json`. The `=` and `<>` operators, `IS DISTINCT FROM`, `DISTINCT`,
  `GROUP BY` and `UNION` work on the column, which failed with
  `operator does not exist: json = json`
  ([Supported Column Types](supported_types.md) lists the comparisons that
  differ from PostgreSQL's).
- A `json` or `jsonb` value keeps its form when a tiered `INSERT` writes the
  cold rows through `coldfront._cold_sink`, and when an `UPDATE` of the
  partition column moves the row. Those writes stored a JSON string without
  its quotes, which made the row unreadable, stored a JSON `null` as `NULL`,
  and stored a `json` document as `jsonb` renders it.
- `jsonb_build_object` and `json_build_object` accept a string literal as a
  value on a read that DuckDB runs, which failed with
  `could not determine polymorphic type because input has type unknown`.
- A top-level dual-tier `UPDATE` or `DELETE` could skip its cold half without
  an error when no hot row matched, so a row in the cold tier stayed
  unchanged. The planner's join order decided whether the cold half ran. For
  example, a primary-key lookup with a time range that spans the watermark
  and leaves a single hot partition lost the write. The cold half now runs in
  a data-modifying `WITH` entry, which PostgreSQL always runs to completion.
- A dual-tier `UPDATE` or `DELETE` run from a prepared statement, or from a
  PL/pgSQL function already called in an earlier transaction, failed at
  `COMMIT` inside a transaction block with "Writing to DuckDB and Postgres
  tables in the same transaction block is not supported", and both tiers
  rolled back.
- A compaction that rewrites a data file larger than 128 MiB keeps every row
  of the file. With a `--target-size-mb` above 128, such a compaction failed
  with `delete data file paths must be unique` or removed rows of the file
  without an error.
- A compaction of a clustered vector table rewrites each partition in cluster
  order, so a search reads little beyond the clusters that the search probes.
  The compactor sorted rows only within groups of files up to the target size,
  so every file of a table written in batches still held every cluster. A
  search then read row groups from every file, and at a 128 MiB target a table
  of batch files larger than about 26 MiB was not compacted at all.
- Two nodes could both hold the bakery for one table when their clocks
  disagreed by more than a few milliseconds. One of the two commits then
  failed with HTTP 409. A bakery ticket is the node's clock. A node could
  acknowledge a peer's claim and then take an older ticket. A node now takes
  no ticket older than an open peer claim. A cold write on the node sleeps
  until the node's clock has passed that claim's ticket. The cold write adds
  up those sleeps across every peer claim that the write waits behind. The
  cold write fails when a further sleep would take that total past ten seconds.
- An `INSERT ... OVERRIDING SYSTEM VALUE` into a decoupled view with a
  clustered vector column stores its rows; the statement failed with
  `syntax error at or near "VALUE"`. A `COPY` into such a view writes that
  clause and failed the same way.
- A cold write and a `COPY` into a decoupled view accept arrays written as
  brace literals, such as `'{a,b}'`.
- A `bytea` constant in a cold write stores its bytes.
- A `real` or `double precision` value in a cold write keeps every digit under
  any `extra_float_digits`.
- A cross-tier move whose condition or new value spells out an interval runs
  under `IntervalStyle = sql_standard`.
- A `MERGE` into a tiered view checks the cutoff on the partition column when
  its `INSERT` action writes an `ARRAY[...]` before that column.
- A `numeric` constant in a cold write keeps every digit; a `numeric` array
  that needs more than 38 digits is refused.
- The compactor is built with library versions that fix known security
  vulnerabilities.

## [1.0.0-beta4] - 2026-11-17

### Changed

- The packages and the base image are built on PostgreSQL 16.16, 17.12 and
  18.7, which fix CVE-2026-6460. PostgreSQL's fix needs C-language extensions
  rebuilt on those versions for full protection, so this release rebuilds
  `coldfront` and `pg_duckdb` on them. An installation built from source needs
  both extensions rebuilt once the server is upgraded.
- The image build needs your pgEdge repository client certificate, passed as
  build secrets, and starts from pgEdge Postgres images named by immutable
  tag.

### Fixed

- The archiver, partitioner, and compactor in the release tarballs and
  packages printed `unknown (built unknown)` for `--version`. The release
  build stamps the version and the build time, as `make build` does.

## [1.0.0-beta3] - 2026-11-06

### Added

- pgvector columns tier like any other column. The archiver writes them to
  Iceberg as `list<float>`, the tiered view keeps the pgvector query interface,
  and writes through the view work unchanged on both tiers. A table may have
  several vector columns, with the Iceberg file layout sorted for one of them.
- `coldfront.vector_train` clusters a vector column with k-means and assigns
  the cold rows to the clusters; a retrain without a new `nlist` keeps each
  centroid's identity and rewrites only the rows whose nearest centroid
  changed. Every cold write assigns each row to its nearest cluster, the
  compactor keeps that layout, and a nearest-neighbour search through the view
  reads the nearest clusters, `nlist` and `nprobe` being per-column settings,
  plus the rows that have no assignment. Grouped, aggregated, windowed and
  `DISTINCT` shapes are recognised; an unrecognised shape scans exactly.
  `coldfront.vector_status` reports cluster health.
- `coldfront.adopt_iceberg_table()` gives a table that already exists in the
  Iceberg catalog a PostgreSQL wrapper view and a registry row, so it reads
  like one ColdFront created. The schema comes from the catalog, and `p_types`
  restores a type Iceberg cannot record. Adoption is read-only unless
  `p_writable => true` arms the write path.
- `coldfront.release_iceberg_table()` hands an adopted table back: the wrapper
  view and the registry row go, and the Iceberg table keeps every row.
- Cold tables are partitioned. The archiver creates a tiered table's Iceberg
  table partitioned the way the hot table is, `month(ts)` or `day(ts)` on the
  time column, led by the LIST column of a two-level table, so each export is
  one partition and a query with a time filter skips the months outside it
  before reading anything.
- `coldfront.create_iceberg_table()` takes `p_partition_cols`, the partitioning
  as DuckDB's own `PARTITIONED BY` terms: `'{month(ts)}'`,
  `'{month(ts), region}'`, `'{"bucket(16, id)"}'`.
- Reads that DuckDB executes accept `date_bin` (rewritten to `time_bucket`),
  `jsonb_build_object` and `jsonb_agg` with their `json_` twins (`ORDER BY`,
  `FILTER` and `DISTINCT` kept), and bound parameters where DuckDB cannot type
  a placeholder. Such reads are planned from their values each execution, so
  `plan_cache_mode = force_generic_plan` cannot run them. A view named in a
  CTE, sub-select or set-operation branch is detected wherever it sits in the
  statement.
- The base image includes a fourth duckdb-iceberg patch, a port of upstream
  d3c3348271, so the month of a `timestamptz` partition column is its UTC month
  whatever the session's time zone.
- `--version` on the archiver, the partitioner and the compactor.
- `COPY <view> FROM` loads a tiered or decoupled table through its view. The
  rows take the same path as an `INSERT`, in batches of
  `coldfront.cold_write_batch_size` rows, with the identity values and defaults
  an `INSERT` would give them. `COPY ... WHERE` and the `FREEZE`, `ON_ERROR`,
  `REJECT_LIMIT` and `DEFAULT` options are refused.
- An `INSERT`, `UPDATE` or `DELETE` nested in a `WITH` entry, on a tiered or
  a decoupled view, goes through the same rewrite as a top-level one: the hot
  statement becomes the entry's body, and the rewrite's own entries (a tiered
  `INSERT`'s source and cold sink, a dual-tier write's cold half) join the
  statement's `WITH` list. With a watermark, `RETURNING` on a nested `INSERT`
  is refused, as on a top-level one; a hot `UPDATE` or `DELETE` keeps it.
- `MERGE INTO` a tiered or decoupled view, on PostgreSQL 17 and later. A
  tiered `MERGE` runs on the tier its `ON` condition bounds the partition
  column to, in PostgreSQL against the hot table or in DuckDB against the
  Iceberg table, and each `INSERT` action's row is checked to belong to that
  tier; a `MERGE` that bounds neither tier is refused. A decoupled `MERGE` runs
  in DuckDB. A `MERGE` nested in a `WITH` entry takes the same path as a
  nested `UPDATE` or `DELETE`.
- A one-dimensional array of a supported type tiers as an Iceberg list, except
  an array of `timestamptz`, `jsonb`, `json`, `interval` or a vector type, and
  reads back as an array of the type its element reads back as, so a
  `smallint[]` reads as `integer[]`. An adopted Iceberg table's list columns
  read as arrays. An array with more than one dimension, or a lower bound other
  than 1, is refused where it is written, since an Iceberg list holds neither.
- An `ALTER TABLE` on a decoupled table's view adds, drops, renames or widens a
  column of its Iceberg table, and the view follows, keeping its owner and
  table-level grants. A vector column and a table adopted read-only are
  refused.

### Changed

- A tiered `INSERT` streams its cold rows: the cold projection, identity values
  and defaults included, runs in PostgreSQL in a second session, at the
  statement's own snapshot, and its rows go straight into the Iceberg writer in
  one pass, with nothing rendered per row. Both tiers see one state of the
  source however other sessions commit meanwhile, and a REPEATABLE READ
  transaction reads its snapshot on both. A source the hook cannot read a
  second time (a volatile or stable function, a temporary table, a `WITH`
  entry, a table the transaction has written, a SERIALIZABLE transaction) is
  read once for both tiers and its cold rows go through `coldfront._cold_sink`,
  whose cost is in proportion to the rows it renders. `cold_rows` in the
  statement's result is `NULL` for a streamed `INSERT`.
- Every append to the cold tier (`INSERT`, `COPY`, the archiver's exports, the
  tiered `INSERT`'s cold sink) uses the async ordering wherever the patched
  duckdb-iceberg is loaded, on a single node as on a mesh: the statement
  uploads its Parquet, and the serializer (the bakery claim, or the node's
  advisory lock) is taken at the transaction's commit, so it wraps only the
  catalog commit and an open transaction blocks no other writer;
  `statement_timeout` bounds the wait for it. A `DELETE`,
  `UPDATE` or `MERGE`, the cross-tier move and `coldfront.vector_train` keep
  the claim-first ordering on every build, since their position deletes name
  the data files a concurrent compaction could rewrite.
- An append to a clustered vector table in the async ordering is checked at
  commit against the live centroid generation: a retrain that committed while
  its rows were being assigned fails the transaction with
  `serialization_failure`, for the client to retry, so no row lands with a
  cluster of a replaced generation.
- The mesh bakery no longer needs the `dblink` extension. Claims, acks,
  releases and orphan reaping run over a libpq loopback connection that the
  extension opens from `coldfront.loopback_dsn`, which must name a unix socket.
  A node that runs Spock refuses cold writes until that setting and
  `snowflake.node` are set, instead of serializing them on the node-local
  lock.
- `coldfront.tiered_views` has an `is_writable` column and a unique constraint
  on `iceberg_table`. Every existing registration is writable, and one relation
  is registered per Iceberg table.
- `coldfront.drop_iceberg_table()` refuses a relation adopted read-only, and
  builds its catalog DDL from the stored Iceberg reference rather than from the
  PostgreSQL schema and table names.
- Registering a tiered table rejects a column whose type has no Iceberg
  mapping, instead of failing at the first archive cycle.
- A refusal of a column type with no Iceberg mapping names the column, whether
  it comes from registration, an archive pass, `create_iceberg_table()` or an
  `ALTER TABLE` on a tiered table.
- The walkthrough's distributed demo shows the bakery at work on one held
  write: the ticket on the writing node, the same claim on its peer, the peer's
  ack, and the ledger cleared once the write commits. After the concurrent
  writes it lists the table's snapshot history.
- Every `coldfront.*` setting is registered: typed, bounded, with its default
  visible in `pg_settings`, and the prefix is reserved, so a mistyped name is
  refused. `coldfront.peer_alive_window_ms` and the build marker
  `coldfront.iceberg_bakery_patch` are superuser-only;
  `coldfront.iceberg_async_parquet` stays session-settable.
- One call, `coldfront.ensure_replicated()`, is the per-node mesh setup step.
  It puts every ColdFront table that replicates by value in the node's default
  replication set: the bakery's claims and acks, the registry and watermark,
  the storage secret, the lifecycle config and the vector routing state. It
  replaces `_ensure_claims_replicated()`, `_ensure_vector_state_replicated()`
  and the `spock.repset_add_table` calls the setup asked for by hand, and
  nothing calls it at run time.
- The archiver, the partitioner and the compactor connect from the libpq
  environment or `--dsn`, as psql does, and read everything else from the
  server: the tables from `coldfront.partition_config`, the cold-store
  credential from `coldfront.storage_secret` and the catalog from the
  `coldfront.warehouse` and `coldfront.lakekeeper_endpoint` settings. A
  deployment YAML is written into the server once with `import`, which also
  takes its `s3:` or `azure:` stanza through `set_storage_secret`; a YAML
  passed to any other run is checked against the server, value by value, and
  refused if it disagrees. The compactor takes no YAML.

- The bakery's dead-peer window `coldfront.peer_alive_window_ms` defaults to
  10 s and is set together with `wal_sender_timeout`: the walsender asks a
  peer for a reply every half of that timeout, so a claim refuses to run
  unless the timeout is positive and below twice the window, naming both. The
  image sets `wal_sender_timeout = 15s`. A peer counts as alive while its
  walsender has a reply inside the window, whatever the walsender's state, so
  a peer that has just reconnected is waited for rather than ruled dead.
- A tiered `INSERT` stores a `numeric` `NaN` as `NULL` in a row that goes to
  the cold tier. Such a row failed the statement with a DuckDB conversion
  error. When the `INSERT` read the row from a PostgreSQL table, it could store
  the `NaN` as `0` instead.
- The `pgedge-coldfront` package installs the example deployment YAML as
  `/usr/share/doc/pgedge-coldfront/examples/config.example.yaml`, and no longer
  as `/etc/pgedge/coldfront/config.yaml`, a file no ColdFront tool reads.

### Fixed

- A crafted `EXTRACT` field name in a query that runs on DuckDB no longer
  reaches DuckDB as SQL. The base image and the pg_duckdb packages apply
  ColdFront's `pg_duckdb-extract-field-quoting` patch, which quotes the field
  name as PostgreSQL's fix for CVE-2026-15741 does.
- A crafted Parquet file read through DuckDB can no longer trigger an
  out-of-bounds write in DuckDB's brotli decoder (CVE-2026-111497) inside the
  PostgreSQL backend. DuckDB 1.5.4 includes brotli 1.1.0, whose decoder
  DuckDB's Parquet reader runs on every Brotli-compressed page. No DuckDB
  release up to and including 2.0.0 has the fix, so ColdFront patches DuckDB
  itself. The base image and the pg_duckdb packages apply the
  `duckdb-brotli-block-switch-v15` patch, a port of brotli 1.1.1's fix.
- A read of an Iceberg table under vended credentials could abort the server
  process, and with it every other session until the server had recovered. The
  duckdb-iceberg build re-created a table's vended secret on every bind in a
  transaction, so a statement that read the table twice (a self-join, a
  `UNION`, a probed vector search) could have a manifest read find no secret
  for a moment, go unsigned to the default endpoint and fail with HTTP 403,
  and the scan state's destructor let that failure escape. The build keeps the
  secret across binds, and a failed manifest read fails the query instead.
- A value a cold write renders as text, a statement's parameter, a streamed
  column or a stored `interval`, took the caller's `DateStyle`, `IntervalStyle`
  and `extra_float_digits`, so a day-first date landed as another date, a
  mixed-sign interval as another interval and a double with fewer digits. Every
  such value is rendered in one canonical form (ISO dates and timestamps,
  full-precision floats, an interval as
  `<months> months <days> days <seconds> seconds`) that PostgreSQL and DuckDB
  read back as the same value whatever the session's settings.
- A tiered table with a column whose name DuckDB parses as a keyword, such as
  `by`, `at` or `show`, registered cleanly and then failed every archive pass.
  A table with such a name archived and then failed every read. Both failures
  come from pg_duckdb passing the name to DuckDB unquoted
  ([duckdb/pg_duckdb#1019](https://github.com/duckdb/pg_duckdb/issues/1019)).
  Registration, an archive pass that tiers or expires data,
  `coldfront.create_iceberg_table()`, `coldfront.adopt_iceberg_table()`, and a
  column change or rename on a table that has a cold tier refuse such a name,
  naming the table or column and the upstream bug.
- `register` and `set` passed most invalid settings, such as `--period yearly`,
  `--premake 0` or `--strategy archive`, to the database. The database refused
  such a setting with a `CHECK` constraint violation (SQLSTATE 23514), and
  `register --print-sql` printed it. On `import`, a negative
  `future_partitions` or an `id_scheme` without `part_mode: id` reached the
  database the same way. `register`, `set` and `import` refuse every setting
  that the database refuses, naming the flag or key and the values that it
  takes; `set` checks the row that its change would leave.
- The compactor accepted a `--target-size-mb` of 0 or less and used a default
  target size instead. An `--orphan-age` of 0 let an orphan pass delete files
  that a cold write had staged but not committed. A negative age failed only in
  the orphan step, after compaction had run. The compactor refuses a value of 0
  or less for either flag before it connects. The refusal names the flag and
  the values that it takes.
- `register` stored a `--column` that was not the table's partition key, even
  one that the table did not have. `set --column` and the `partition_column`
  key on `import` did the same. The partitioner ignored the stored column, and
  the archiver used it in place of the partition key. `register`, `set` and
  `import` refuse such a column, naming the flag or key and the table's
  partition key. On a two-level table, the commands refuse only a column that
  the table lacks.
- A tab or a newline inside a string literal of a write through a tiered or
  decoupled view reached the tier as a space, with no error. The rewrite put
  the statement on one line for its result-relation search and replaced every
  tab and newline, inside literals too. A value bound as a parameter was
  unaffected. The rewrite replaces only the newlines outside quotes, so a
  literal keeps its tabs and newlines on either tier.
- A bakery acknowledgement could outlive the claim it answered: a peer ruled
  dead acknowledged the claims it had missed once it caught up, and the rows
  stayed on every node. A node keeps an acknowledgement only while it still
  holds the claim, and `coldfront.claim_acks` moves to Spock's
  insert-only replication set so each node deletes only its own copies.
- A deployment YAML could name a warehouse other than the server's: the
  archiver ignored the file's `iceberg.*` keys, the compactor acted on them,
  and a file with both an `s3:` and an `azure:` stanza was refused by the
  archiver and silently taken as Azure by the compactor. Both binaries now read
  the catalog and the store from the server, and a file that disagrees with it
  is refused.
- The archiver registered a tiered table as two statements, the view and then
  the registry row, so a mesh peer briefly had the view without the row its
  hook needs, and a write there failed. The registration is one transaction.
- A prepared `INSERT` into a tiered view whose source held a bound parameter
  inside a sub-select or a function in `FROM` failed with "there is no
  parameter $1". The parameter now carries through the rewrite wherever it
  sits.
- On a server that did not preload coldfront, `CREATE EXTENSION coldfront`
  succeeded and every session then ran without the extension's hooks: no write
  routing, no DDL mirroring, and no refusal of `DROP` or `TRUNCATE` on a tiered
  table. The extension now refuses to load outside `shared_preload_libraries`,
  so `CREATE EXTENSION` fails with an error that names the setting.
- A write that reached a tiered view through its `INSTEAD OF INSERT` trigger
  rather than the hook (a `COPY`, an `INSERT` nested in `WITH`, a session or a
  node without the hook) wrote cold rows with NULL identity and default values
  and without the table's claim. The trigger is gone: the hook is the only
  write path.
- A tiered `INSERT` whose `WITH` clause held an entry that modifies data
  (`WITH moved AS (DELETE … RETURNING …) INSERT INTO <view> SELECT … FROM
  moved`) failed with "`WITH` clause containing a data-modifying statement must
  be at the top level", because the rewrite folded the clause into its source
  sub-query. The clause's entries now open the rewritten statement. On a
  decoupled view, where the source runs in DuckDB, such an entry is refused
  with an error that says so instead of DuckDB's parser error.
- A tiered `INSERT` with a second `INSERT` into the same view nested in its
  `WITH` was rewritten into a statement with a syntax error. A statement that
  writes a tiered view more than once is now refused.
- A dual-tier `UPDATE` or `DELETE` with a leading `WITH` inside a plpgsql
  function or `DO` block failed with a syntax error, because the rewrite put
  its own `WITH` ahead of the statement's. The statement's entries now open
  the rewritten statement.
- A hot `UPDATE … FROM`, `DELETE … USING` or correlated sub-select on a
  tiered view failed with "missing FROM-clause entry" when the statement gave
  the view no alias, because the deparser qualifies the view's columns by its
  name and the rewrite swapped the relation alone. The retargeted relation now
  takes the view's name as its alias. A cold `UPDATE … FROM` or `DELETE …
  USING` a PostgreSQL table failed in DuckDB, which did not know the table; it
  is now read through `pglocal`, as an `INSERT`'s source is.
- A tiered `INSERT … SELECT` ran its source once per tier. A source whose
  rows differed between the two runs landed some rows in both tiers and others
  in neither, and when the hot table had no identity column, or the statement
  supplied one, a source table written earlier in the same transaction lost
  its cold rows, with no error either way. Such a source now runs once and
  both tiers read that result; a source is read a second time, by the cold
  stream, only where the hook proves the second read sees the same rows. An
  untyped literal in the source keeps the target column's type, and
  `OVERRIDING SYSTEM VALUE` works.
- On PostgreSQL 17 and 18, a transaction block in which a statement had failed
  could not be ended in a database with the extension: `ROLLBACK`, `COMMIT`
  and `ROLLBACK TO SAVEPOINT` failed with "ResourceOwnerEnlarge called after
  release started", and the session stayed in the failed transaction until it
  disconnected. They now end the block.
- On a mesh, a column change, a hot-table rename or a view rename on a tiered
  table failed to apply on the peers. Spock replicated the statement together
  with the view and registry changes the originating node's DDL hook made, and
  each peer's hook made them again, so the peers kept the old columns or name
  and stopped receiving the originating node's later writes. Only the
  statement replicates now, and each peer makes its own view and registry
  changes.
- The archiver gave two LIST values that map to the same child name, such as
  `eu-west` and `eu_west`, a single child, archived that child's oldest
  partition twice and failed the second cutover. It now refuses them before
  creating anything, as the partitioner did. `partitioner set --period` did not
  re-check the table name's length, so a name too long for daily partitions
  could be switched to daily. `set` now checks it when the period changes.
- After one cold write on a mesh, an app role could run any SQL as the loopback
  connection's user through the `coldfront_self` dblink connection the claim
  left open in its session, and by setting `coldfront.dblink_self` it could
  make the loopback run functions of its own as that user. An app role can no
  longer reach the loopback or set its connection string, and the loopback
  resolves names in `pg_catalog` only.
- An app role could make the extension's `SECURITY DEFINER` functions run
  functions of its own as the extension's owner, since they looked up type
  names in the role's temporary schema before `pg_catalog`. They now search
  that schema last.
- The compactor read a table before taking its bakery claim. A run that had to
  wait for a cold write then had its commit refused and exited with an error,
  and an orphan-file pass with `--orphan-age 0s` could delete the files that
  write had just committed. Each step now reads the table under its claim.
- The compactor claimed a table made by `coldfront.create_iceberg_table()`
  under a different spelling of its Iceberg reference than the one cold writes
  to it claimed, so compaction and snapshot expiry did not wait for those
  writes. Every registration now stores the reference with each part quoted,
  which is how the archiver and the compactor spell it.
- On a server that has `output_plugin_libraries` (PostgreSQL 16.15, 17.11 and
  18.6), no Spock subscription could create its replication slot, because the
  setting's default leaves out `spock_output`. The Docker image adds
  `spock_output` to it on mesh nodes, and the per-node configuration in the
  usage guide lists it.
- Backends that shared one `duckdb.temporary_directory` overwrote each other's
  spill files, since DuckDB numbers them from zero per instance, and a backend
  whose DuckDB instance ended deleted its peers' spills. Each backend now
  spills into its own subdirectory of the configured path, and the files of a
  departed backend are removed.
- A transaction that made two cold writes to the same table on a mesh hung on
  its own first claim. A transaction now holds one claim per table.
- A writer terminated in the middle of its claim could leave a claim that the
  node's next writer on that table waited behind indefinitely.
- A cold write on a mesh that failed or was cancelled during its claim left an
  advisory lock held for the rest of the session, and the node's other writers
  on that table waited on it. Every lock the claim takes now ends with a
  transaction.
- A mesh session whose loopback connection had died failed every later cold
  write. The loopback now reconnects.
- `CREATE EXTENSION coldfront` failed on a database the standalone partitioner
  had already set up ("table partition_config is not a member of extension"):
  the extension now adopts that table, registrations included.
- The pg_duckdb packages for different PostgreSQL majors could not be installed
  side by side: each claimed the same build-id link for the bundled
  `libduckdb.so`. The RPMs contain no build-id links and the DEBs no longer
  produce dbgsym packages.
- `partitioner import` refused a file without a `postgres` section, which is
  what `export` writes, even with `--dsn` given. A tables-only file now
  imports, each table validated as tiered when it has a `hot_period` and as
  partition-only otherwise.
- The walkthrough's guide ran whatever archiver image an earlier run had built,
  because the `archiver` service sits behind a Compose profile that
  `up --build` skips. The guide now builds that image at bring-up.
- A read through a tiered view inside a transaction sees the transaction's own
  cold writes (`UPDATE`, `INSERT` and `DELETE`), and a cross-tier move finds a
  cold row the same transaction inserted. The view's cold branch and the
  move read the Iceberg table through the catalog's table entry
  (`duckdb.query`), as a decoupled view does; the plan is the same
  `ICEBERG_SCAN` with the same pushdown.
- The walkthrough's Lakekeeper database had no named volume, so `docker compose
  down` without `-v` kept the PostgreSQL and object-store data and lost the
  catalog: the next `up` had no warehouse and no table metadata. It has the
  `lkdata` volume, and the teardown text names it.
- The hint on a refused `TRUNCATE` of a tiered relation said to truncate each
  tier, a statement the same check refuses. It names what the check allows:
  the hot partitions one at a time and a `DELETE` through the view for the
  cold rows, or the `DELETE` alone for an iceberg-only view.
- The compactor's snapshot expiry reported its flags, not its result: the dry
  run ignored `--expire-older-than` and the real run printed the
  `--expire-retain-last` value as the kept count. Both now count the snapshots
  the expiry keeps, the dry run from the staged metadata.
- A nearest-neighbour search by negative inner product (`<#>`) on a tiered or
  decoupled view failed with "syntax error at or near >" whenever DuckDB ran
  it, since DuckDB has `<=>` and `<->` as operators of its own and no `<#>`.
  The read now spells it as the function DuckDB has under the same name,
  `list_negative_inner_product`; `<=>` and `<->` are unchanged.
- The JSON operators `#>`, `#>>`, `?`, `?|`, `?&`, `@>` and `<@` failed
  whenever DuckDB ran a tiered or decoupled read. DuckDB has no JSON form of
  these operators, so `#>` failed with "syntax error at or near #". The read
  rewrite turned the documented `data::jsonb` cast into `json`, so `?` failed
  with "operator does not exist: json ? text". The read rewrite now turns each
  operator, and the function behind each operator, into DuckDB's JSON
  functions. A path or key must be a constant or a bound parameter. ColdFront
  plans a read from its bound values on every execution when a parameter is an
  operand of these operators. The rewritten reads return PostgreSQL's answers
  with two exceptions. DuckDB writes a returned container or number in its own
  form. The `@>` and `<@` operators never match an integer against the same
  value written as a decimal.
- The bakery's dead-peer check looked a peer's walsender up by a subscription
  name it assumed, `sub_<peer>_from_<node>`. On a mesh whose subscriptions are
  named any other way every peer counted as dead, no cold write waited for a
  peer's ack, and concurrent cold writes from different nodes failed with
  Lakekeeper's `409 CatalogCommitConflicts`. Each node now publishes the slot
  name of each of its subscriptions in `coldfront.peer_slots` through
  `coldfront.ensure_replicated()`, the check finds a peer's walsender by the
  name that peer published, and a claim refuses to run, naming the peer, while
  a peer has published no slot for its subscription from this node, or one the
  node does not have. A subscription can have any name, and
  `ensure_replicated()` is run again on a node whose subscriptions change.
- Once a `DROP COLUMN` returned a tiered table to an earlier schema, the next
  column change failed in the Iceberg mirror with "Attempted to add schema
  with id N, but this already exists in the table!" and rolled back the
  hot-side change with it, because duckdb-iceberg numbered each new schema one
  above the current one. The base image's fifth duckdb-iceberg patch, a port
  of upstream c1cfe2ef, numbers it above the highest schema id in the
  metadata.
- A compaction removed the delete files of data files it left alone, so the
  rows deleted from those files came back. iceberg-go removes every delete file
  attached to a file it rewrites, and duckdb-iceberg on DuckDB 1.5 writes no
  `referenced_data_file` for a delete file, so iceberg-go attaches each one to
  every data file of its partition. The compactor keeps a delete file while any
  data file it can apply to is left out of the rewrite.
- A `numeric` `NaN` in a tiered table read back as `0` through the view once
  the table had a cold tier, and was archived as `0`: pg_duckdb and DuckDB's
  `postgres` extension read `NaN` as zero, and Iceberg's decimal has no `NaN`.
  The hot table now refuses `NaN` when it is written, and an archive pass
  refuses a table that already holds one, with an error that names the column's
  check constraint.
- An `infinity` in a tiered table's `date`, `timestamp` or `timestamptz`
  column stopped every archive pass that reached its row with duckdb-iceberg's
  "Cannot write infinity/-infinity", which names no column, because Iceberg has
  no infinity. The hot table now refuses it when it is written, and an archive
  pass refuses a table that already holds one, with an error that names the
  column's check constraint.
- A column `ALTER TABLE` on a tiered table dropped every grant on its view and
  left the view owned by whoever ran the `ALTER TABLE`, so an application role
  lost access until `grant_app_access` ran again. The rebuilt view now keeps
  the owner and table-level grants the view had. The hook rebuilds it as the
  extension's owner, so a column change or a rename needs neither ownership of
  the view nor `CREATE` on its schema, and the hook's own registry lookups and
  updates need no privilege on the registry: a rename needs only what
  PostgreSQL checks for it, and a column change also needs the cold access
  `grant_app_access` gives, `SELECT` on the registry included, since the
  Iceberg change runs as the role that makes it.
- A role with no access to schema `coldfront` could not read or write through
  a view, or alter, rename, truncate or drop a table, even one of its own that
  ColdFront does not manage: the hooks read the registry as that role, and the
  statement failed with `permission denied for schema coldfront`. The hooks
  now read it as the extension's owner.
- A decoupled `INSERT ... SELECT`, a cold `UPDATE ... FROM` and a cold
  `DELETE ... USING` read a `numeric` `NaN` in their PostgreSQL table as `0`,
  with no error, so the write stored `0` or matched rows against `0`. Such a
  write now stores `NULL` and matches no row against it. The base image builds
  DuckDB's `postgres` extension at duckdb-postgres `4053b617`, which reads the
  value as `NULL` instead of `0`.
- A timestamp or interval literal in a decoupled `INSERT`, a tiered
  `INSERT ... SELECT`, or a cold `UPDATE` or `DELETE` that stays in one tier
  reached DuckDB spelled in the session's `DateStyle` and `IntervalStyle`.
  Under a `DateStyle` other than ISO, or an `IntervalStyle` that DuckDB does
  not read, the statement failed with a DuckDB conversion error. ColdFront now
  renders those statements with ISO timestamps and verbose PostgreSQL
  intervals whatever the session's settings. In them, an interval literal with
  mixed signs, such as `interval '-1 month +2 days'`, failed under every style
  but the verbose one and now works under all of them.
- With static credentials, a ColdFront container recreated on its data volume
  and a new standby could not read cold data until someone ran
  `coldfront.materialize_storage_secret()` on them, because DuckDB keeps the
  secret file outside PGDATA. The image now runs
  `coldfront-materialize-secret.sh` at every start, which writes the file when
  it is absent. On a node that Patroni starts, the Patroni runbook runs the
  same script as a callback.

## [1.0.0-beta2] - 2026-08-08

### Added

- `coldfront.drop_iceberg_table()` drops a decoupled or tiered table, with
  purge or keep-files for the stored objects.
- Vended object-store credentials, so cold access can use short-lived
  credentials issued by Lakekeeper instead of static keys.
- Cross-tier row relocation: an `UPDATE` that moves a row's partition key
  across the cutoff now moves the row between tiers.
- Multi-arch base images: linux/amd64 and linux/arm64.
- An interactive walkthrough with four demos, runnable in Codespaces.

### Changed

- DuckDB 1.5.4 via the merged pg_duckdb PR #1025.
- Registration refuses unlogged relations, names that the partition naming
  scheme cannot represent, and names differing only by case.

### Fixed

- Cold-tier writes are refused on a standby in every path that reaches them.
- Exotic partition bounds parse correctly, DEFAULT partitions are refused, and
  timestamp-without-time-zone bounds are handled.
- `oid` columns are rejected as unsupported rather than failing later.
- Same-node cold writers serialise through a node-local advisory lock, and
  bakery acknowledgements match on the spock node name.
- Permanent cutover errors stop immediately instead of being retried.

## [1.0.0-beta1] - 2026-06-18

First public beta of pgEdge ColdFront. Pre-release software; not for production
use.

### Added

- Tiered mode keeps recent data in native PostgreSQL partitions and archives
  older data to Apache Iceberg on a watermark, presented to the application as
  a single unified view.
- Decoupled mode stores a table entirely in Iceberg from the first row, with
  PostgreSQL holding a thin wrapper view and the `coldfront` extension handling
  every data-modifying statement on that view.
- Horizontal scale-out for decoupled mode across multiple PostgreSQL nodes
  sharing one Lakekeeper catalog and one object store, serialised by the bakery
  protocol; the protocol implements Lamport mutual exclusion with the
  Ricart-Agrawala optimisation and its safety is verified in TLA+.
- The coldfront PostgreSQL extension at version 1.0.
- Archiver and partitioner binaries for the tiered workflow, plus a separate
  compactor for Iceberg table maintenance.
- Support for PostgreSQL 16, 17, and 18 on stock upstream builds, with Iceberg
  reads and writes through pg_duckdb.
- Support for any S3-compatible object store, Azure Blob Storage, and Google
  Cloud Storage.
