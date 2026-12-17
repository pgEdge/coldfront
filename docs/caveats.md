# Understanding ColdFront Caveats

A tiered or decoupled table behaves like an ordinary PostgreSQL table, but
the hot/cold split and the cold tier's DuckDB execution show through in a
few places: SQL statements that need special handling (`jsonb` operators,
`WITH`, `MERGE`, `TRUNCATE`, `COPY`), transaction and isolation semantics
that differ from native PostgreSQL, and a few naming and infrastructure
requirements. Keep the following in mind when running tiered or decoupled
tables:

- A `jsonb` column reads as `jsonb`, and DuckDB runs the read. The `->`/`->>`
  operators work, and ColdFront translates `jsonb_array_length`,
  `jsonb_build_object` / `jsonb_agg` and `date_bin`. ColdFront also rewrites
  the `#>`, `#>>`, `?`, `?|`, `?&`, `@>` and `<@` operators and the functions
  behind them. A path or key for these operators must be a constant or a bound
  parameter. The `@>` and `<@` operators never match an integer against the
  same value written as a decimal. A comparison of two `jsonb` values differs
  from PostgreSQL's in three cases. A join `USING` a `jsonb` column is
  refused; write the condition with `ON`. ColdFront refuses every ordering of
  `jsonb` values, `=` on an array that holds `jsonb`, and every other jsonb
  operator and function on cold or cross-tier reads and in the condition of a
  cold write, such as `||`. A hot-only read of the view runs in PostgreSQL
  with full jsonb (see [Supported Column Types](supported_types.md)).
- DuckDB gives the values of a `COALESCE`, a `CASE`, a multi-row `VALUES` list
  or a `UNION` one decimal type of at most 38 digits. When those values need
  more digits before and after the point together, DuckDB rounds a value to
  fit; ColdFront refuses only a `numeric` array constant that needs more.
- A read through a view runs its statement through pg_duckdb, which renders an
  interval literal in the session's `IntervalStyle`. DuckDB reads the
  `postgres_verbose` style whatever the signs of an interval's fields, and the
  `postgres` style unless a positive field follows a negative one; it refuses
  the `sql_standard` and `iso_8601` styles. Set `IntervalStyle` to
  `postgres_verbose` in a session whose reads spell out such an interval.
- Cross-tier isolation differs from PG-native isolation. The cold tier reads
  a table as it was when the transaction first reads it, and keeps that state
  until the transaction ends, at every isolation level: a commit by another
  session after that read stays invisible to the transaction. A cold table
  that the transaction first reads later shows the commits made until that
  read, so at REPEATABLE READ and SERIALIZABLE two cold tables can be read as
  of different points in the transaction. The hot tier follows PostgreSQL's
  own isolation level, so at READ COMMITTED a later statement can see new hot
  rows but not new cold rows of a table that the transaction has read. Within
  one transaction, a read of a tiered or decoupled table sees the
  transaction's own writes on both tiers. The held state is also why the
  compactor's `--expire-older-than` must stay longer than the longest
  transaction that reads the table (see
  [Compacting the Cold Tier](compaction.md)).
- A cold write in a transaction block that has already read the same cold
  table works from the state that the transaction read. A cold `DELETE` then
  fails at `COMMIT`, with an error that asks for the `DELETE` to be run again,
  when another session committed to the table after that read; run the
  transaction again. A cold `UPDATE` or `MERGE` of a row that another session
  changed after that read stores both versions of the row. Run such a write
  as its own statement, or in a transaction block that has not read the
  table: the write then reads the table after it takes the table's claim, and
  sees every committed change.
- One transaction block cannot hold both a PostgreSQL write and a cold-tier
  write unless `duckdb.unsafe_allow_mixed_transactions` is on. pg_duckdb
  refuses the pair ("Writing to DuckDB and Postgres tables in the same
  transaction block is not supported"), at the PostgreSQL write when it comes
  second and at `COMMIT` when it came first. A cold-tier write here is a
  tiered `UPDATE` or `DELETE` whose `WHERE` bounds the cold tier, or any write
  to a decoupled table. The statements that write both tiers themselves (a
  dual-tier `UPDATE` or `DELETE`, a tiered `INSERT` with cold rows, a
  cross-tier move) set the parameter `LOCAL` for the rest of their
  transaction, so the block they ran in accepts later writes of either kind.
  You can set it yourself, `SET LOCAL duckdb.unsafe_allow_mixed_transactions =
  on`, at your own risk: pg_duckdb commits the Iceberg snapshot at
  `PRE_COMMIT`, so a backend crash between that and the PostgreSQL commit
  record keeps the cold write and loses the PostgreSQL writes.
- A cold `UPDATE`, `DELETE` or `MERGE` records the rows it changes or removes
  in position-delete files. A query reads all of a table's position-delete
  files, whichever partitions the query reads, so the files slow every query
  on the table until a compaction rewrites the data files that the delete
  files name (see [Compacting the Cold Tier](compaction.md)).
- In decoupled mode, pg_duckdb commits the Iceberg snapshot at PRE_COMMIT, so a
  backend crash after that but before the PG commit record leaves the Iceberg
  write committed and the PG side lost. A crash after the Parquet upload but
  before the commit POST leaves unreferenced objects, which the compactor's
  orphan pass reclaims.
- In decoupled mode, concurrent writes from multiple PG nodes are serialized
  PG-side by the bakery protocol: every iceberg-only `INSERT` goes through
  `coldfront._exec_iceberg_with_claim`, which holds a globally-ordered
  Snowflake ticket and waits for its turn before committing to Lakekeeper.
  There are no 409 conflicts and no app-level retries. The protocol is
  Lamport-1978 mutex with the Ricart-Agrawala (1981) deferred-reply
  optimization; claims and acks replicate as Spock rows and it stays safe under
  Spock's asymmetric apply (modeled in
  [docs/formal/Bakery.tla](https://github.com/pgEdge/ColdFront/blob/main/docs/formal/Bakery.tla)).
  The bakery requires the `snowflake` extension, the `coldfront.loopback_dsn`
  GUC (the node's loopback, a unix-socket DSN), and a one-time
  `SELECT coldfront.ensure_replicated()` call on every node after Spock mesh
  setup; see
  [The Bakery Protocol](architecture_decoupled.md#concurrency-horizontal-scaling-the-bakery-protocol).
  Sync-rep is **not** required. The throughput ceiling is Lakekeeper's commit
  rate, not the writer count.
- For direct table access, `_events` is the hot heap (tiered mode only).
  `ice.public.<name>` is the Iceberg table - only addressable via
  `iceberg_scan(...)` or `duckdb.raw_query('… ice.… …')`, never via
  PG-native 3-part names.
- A tiered `INSERT` streams its cold rows: the cold projection runs in
  PostgreSQL, in a second session the DuckDB `postgres` extension opens from
  `coldfront.local_pg_dsn`, and its rows go straight into the Iceberg writer
  in one pass. An omitted IDENTITY column takes `nextval()` on the hot table's
  sequence, so cold ids share it with the hot side, and an omitted column with
  a DEFAULT takes it. The hot rows are one set-based `INSERT`. The second
  session reads the source at the statement's own snapshot, so both tiers see
  one state of the tables whatever another session commits meanwhile, and a
  REPEATABLE READ transaction reads its snapshot on both tiers. A source the
  stream cannot read the same way twice (a volatile or stable function such as
  `now()`, a temporary table, a `WITH` entry, a table the transaction has
  written, a SERIALIZABLE transaction, or a second table-reading `INSERT` in
  one READ COMMITTED transaction) goes through
  `coldfront._cold_sink` instead, which renders each row in plpgsql and writes
  Iceberg in batches of `coldfront.cold_write_batch_size` rows, as does a
  server without `coldfront.local_pg_dsn`. The statement's `cold_rows` column
  is `NULL` when the cold rows streamed. A value that reaches the second
  session or DuckDB as text is rendered in a form every reader takes as the
  same value, whatever the caller's `DateStyle`, `IntervalStyle` or
  `extra_float_digits`.
- `COPY <view> FROM` reads the rows with PostgreSQL's `COPY` reader and writes
  them through that same `INSERT` path, `coldfront.cold_write_batch_size` rows
  per `INSERT`. The format options are the reader's, and a supplied value for a
  `GENERATED ALWAYS` identity column is kept, as `COPY` into a table keeps it.
  `COPY ... WHERE` and the `FREEZE`, `ON_ERROR`, `REJECT_LIMIT` and `DEFAULT`
  options are refused.
- An `INSERT`, `UPDATE` or `DELETE` nested in a `WITH` entry goes through the
  same rewrite as a top-level one. With a watermark an `INSERT`'s row may go
  cold, so `RETURNING` on it is refused, as on a top-level `INSERT`; a hot
  `UPDATE` or `DELETE` keeps `RETURNING`, a cold or dual-tier one cannot
  return rows or read another `WITH` entry (its DuckDB half does not see
  them), and a cross-tier move cannot be a `WITH` entry. A statement may write
  a tiered view once, and the nested write may not have a `WITH` clause of
  its own. On a decoupled view the source runs in DuckDB, so a `WITH` entry
  that modifies data is refused (DuckDB would run its write outside the
  transaction), and a nested `INSERT` may not read another `WITH` entry. A
  statement that holds a nested write and also reads a tiered view runs in
  DuckDB as a whole, and pg_duckdb refuses it ("DuckDB does not support
  modifying CTEs"); read the hot table, or split the statement.
- `MERGE INTO <view>`, on PostgreSQL 17 and later (16 allows `MERGE` on tables
  alone), runs on the tier its `ON` condition bounds the partition column to
  (`AND t.ts >= '<cutoff>'` for the hot tier, `AND t.ts < '<cutoff>'` for the
  cold tier): a hot `MERGE` runs in PostgreSQL against the hot table
  and keeps `RETURNING`, a cold one in DuckDB against the Iceberg table. Each
  tier sees its own rows alone, so a `MERGE` that bounds neither tier is
  refused, and an `INSERT` action's row must belong to the statement's tier: a
  hot `MERGE` refuses a row below the cutoff, a cold one a row at or after it;
  insert such rows with `INSERT`, which splits them. A cold `INSERT` action
  must give the identity column a value (`OVERRIDING SYSTEM VALUE` for a
  `GENERATED ALWAYS` one), a cold `MERGE` cannot return rows, and a
  `WHEN NOT MATCHED BY SOURCE` action must bound the same tier in its own
  condition. A `MERGE` that sets the partition column is refused (run the
  change as an `UPDATE`), as is one on a table with a clustered vector column
  and one whose source reads the view. A `MERGE` nested in a `WITH` entry
  takes the same path as a nested `UPDATE` or `DELETE`. On a decoupled view
  every `MERGE` runs in DuckDB.
- `TRUNCATE` on a registered relation, or on the hot table behind a tiered one,
  fails with an error, because the cold rows in Iceberg would stay visible
  through the view.
- A table or column with a cold tier cannot have a name that PostgreSQL leaves
  unquoted but DuckDB parses as a keyword. With DuckDB 2.0.1 those names are
  `anti`, `asof`, `at`, `by`, `describe`, `glob`, `lambda`, `pivot`,
  `pivot_longer`, `pivot_wider`, `positional`, `qualify`, `semi`, `show`,
  `summarize`, `unpack` and `unpivot`. pg_duckdb passes a table or column name
  to DuckDB quoted the way PostgreSQL quotes it, so such a name reaches DuckDB
  bare even when the query quotes it. Every query pg_duckdb runs against the
  table or column then fails with a DuckDB `Parser Error`
  ([duckdb/pg_duckdb#1019](https://github.com/duckdb/pg_duckdb/issues/1019)).
  ColdFront refuses such a column name wherever a column gets a cold tier:
  tiered registration, an archive pass that tiers or expires data,
  `coldfront.create_iceberg_table()`, `coldfront.adopt_iceberg_table()`, and an
  `ADD COLUMN` or `RENAME COLUMN` on a table that already has a cold tier.
  ColdFront refuses such a table name at tiered registration, in
  `coldfront.create_iceberg_table()` and `coldfront.adopt_iceberg_table()`, and
  in a `RENAME` of the view or the hot table of a table that already has a cold
  tier. Partition-only registration, without a hot period, accepts a table with
  such a name or column. ColdFront does not refuse a DuckDB keyword that the
  DuckDB parser accepts as a name, such as `columns`.
- Iceberg on Azure ADLS Gen2 requires Blob soft-delete, container soft-delete,
  and change feed (blob events) to be OFF on the storage account. Lakekeeper
  warehouse creation otherwise fails with HTTP 409 ("This endpoint does not
  support BlobStorageEvents or SoftDelete"). Disable those features on the
  storage account before using it as a cold tier.
- A cold write refuses a `jsonb` value that PostgreSQL did not render, such as
  one built with `jsonb_build_object` or computed from the row, and an
  `ALTER TABLE` refuses to change a column to `jsonb`, because ColdFront
  stores `jsonb` as the text PostgreSQL renders. For the rules, see
  [Supported Column Types](supported_types.md).
- A cold-tier write that reads an ordinary PostgreSQL table, such as an
  `UPDATE ... FROM` or a `MERGE` from one, stores a `numeric` `NaN` from that
  table as `NULL` and stores an array renumbered to start at 1, with no error.
  [Supported Column Types](supported_types.md) lists the writes that do this
  and shows how to check a source table first.
