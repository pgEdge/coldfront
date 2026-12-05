# Supported Column Types

ColdFront maps each column of a tiered or decoupled table to an Iceberg type.
This page lists the PostgreSQL column types that ColdFront supports, and
describes the types that behave differently in the cold tier.

ColdFront supports the following PostgreSQL column types:

- `bigint`.
- `integer`.
- `smallint`.
- `real`.
- `double precision`.
- `boolean`.
- `timestamp with time zone`.
- `timestamp without time zone`.
- `date`.
- `time without time zone`.
- `uuid`.
- `text`.
- `varchar(N)`.
- `char(N)`.
- `bytea`.
- `numeric(P,S)`, with a precision of at most 38.
- `jsonb` and `json`.
- `interval`.
- `vector(N)` and `halfvec(N)` from pgvector; see
  [Working with Embeddings](usage_vectors.md).
- one-dimensional arrays of most of these types; see
  [Supported Array Types](#supported-array-types).

ColdFront rejects every other data type when you register a tiered table or
create a decoupled table. The rejected types include:

- unbounded `numeric`.
- `xml` and `tsvector`.
- range and multirange types.
- custom enums and composite types.
- the `sparsevec` type of pgvector.
- `inet`, `cidr` and `oid`.
- the arrays that [Supported Array Types](#supported-array-types) lists as
  refused.

ColdFront does not fall back to `varchar` for an unsupported type, because a
silent loss of precision or identity is worse than no support. pg_duckdb
cannot process `inet`, `cidr` or `oid` in any Iceberg-backed query, so no cast
makes those types readable. Store IP data as `text` and `oid` values as
`bigint` instead. You can still index and compare the values, and cast the
values on the hot side if needed.

## Storing Values That Need Special Handling

Some supported types behave differently in the cold tier. This section
describes those types.

### Storing `NaN` and Infinity Values

Iceberg cannot hold a `numeric` `NaN`. Iceberg also cannot hold an `infinity`
or `-infinity` value in a `date`, `timestamp with time zone` or `timestamp
without time zone` column. The same limits apply to array elements. ColdFront
handles those values as follows:

- The hot tier of a tiered table refuses the values with a check constraint
  named `coldfront_guard_<column>`.
- The cold tier refuses an infinity.
- The cold tier stores a `numeric` `NaN` from PostgreSQL as `NULL`. Such a
  `NaN` comes from the rows that a tiered `INSERT` sends to the cold tier, or
  from a PostgreSQL table that a cold write reads.
- DuckDB refuses a `'NaN'` literal or bound parameter in a statement that
  DuckDB runs, such as a decoupled `INSERT` or a cold `UPDATE`. The decimal
  type of DuckDB has no `NaN`.

The archiver adds the `NaN` and infinity constraints at the first archive pass
that tiers a partition of the table. The archiver validates the constraints
once the bootstrap transaction of that pass has committed. The hot table
accepts a refused value until then. Each archive pass then stops with an error
that names the constraint, until you fix the row. The next pass validates the
constraint and tiers the table.

A column that an `ALTER TABLE` adds through the DDL hook gets a constraint in
the same statement. PostgreSQL validates that constraint against every row of
the hot table. An `ADD COLUMN` therefore fails when the constraint refuses the
column default, such as `DEFAULT 'NaN'`. The constraint of a renamed column
takes the new column name. A column whose name is longer than 47 bytes gets a
constraint named after a hash of the name.

Some cold writes read a PostgreSQL table through the `postgres` extension of
DuckDB. Those writes include:

- a cold `UPDATE ... FROM` or `DELETE ... USING`.
- a `MERGE` whose source is a PostgreSQL table.
- an `INSERT ... SELECT` into a decoupled table.

The `postgres` extension reads a `numeric` `NaN` as `NULL`, also inside an
array, and drops the lower bound of an array. ColdFront cannot refuse those
values on that path. The write stores `NULL` for the `NaN`, and stores the
array numbered from 1, with no error. The conditions of the write compare the
changed values. An unbounded `numeric` column reads as `double precision`, so
a `NaN` in that column fails the cast to a `numeric(P,S)` column instead. A
condition that names `'NaN'` fails in such a write, because DuckDB does not
accept `'NaN'` as a `numeric` value.

To keep those values out of the cold tier, check the source table in
PostgreSQL before the write. Fix or remove the rows that hold the values.

The following query counts those rows in a source table `staging` with a
`numeric` column `amount`, a `numeric` array `amounts` and an array `tags`:

```sql
SELECT count(*)
  FROM staging
 WHERE amount = 'NaN'
    OR 'NaN' = ANY (amounts)
    OR array_ndims(tags) > 1
    OR array_lower(tags, 1) <> 1;
```

List every `numeric` column, `numeric` array and array column of your source
table the same way. A count of `0` means that the write stores those columns
unchanged.

### Storing Character, JSON and Interval Values

ColdFront stores the following types as `varchar` in Iceberg:

- A `char(N)` value reads back as `character varying`, unpadded, because
  pg_duckdb has no fixed-length `char` type. Values, comparisons and
  `length()` round-trip without loss. Use `text` or `varchar` if blank-padded
  display matters.
- A `json` or `jsonb` value keeps its type on read; see
  [Working with JSON Columns](#working-with-json-columns).
- ColdFront writes an `interval` value as `<months> months <days> days
  <seconds> seconds`. PostgreSQL and DuckDB both read that text as the same
  value, and the view casts the text back to `interval` on read.

## Working with JSON Columns

DuckDB holds a `json` or `jsonb` value as text. This section describes what
differs from PostgreSQL in the statements that DuckDB runs: a read that
reaches the cold tier, and the part of a cold write that DuckDB evaluates. A
read that PostgreSQL runs itself has none of these limits; see
[Running a Read in PostgreSQL](#running-a-read-in-postgresql).

### Reading JSON Values

A read returns a `jsonb` column as `jsonb` and a `json` column as `json`. A
`::jsonb` cast and the results of `->`, `#>`, `jsonb_build_object` and
`jsonb_agg` are `jsonb` as well, and an `array_agg` of such values is
`jsonb[]`.

Inside the statement, the `::text` cast of an extracted or built value returns
DuckDB's compact text, such as `{"b":1}`. The value that PostgreSQL receives
is `jsonb`, and PostgreSQL renders that value as usual.

### Using JSON Operators and Functions

The following operators and functions work on a `jsonb` value:

- the `->`, `->>`, `#>`, `#>>`, `?`, `?|`, `?&`, `@>` and `<@` operators.
- the `json_extract_path` and `jsonb_extract_path` functions and their `_text`
  forms.
- the `jsonb_exists`, `jsonb_exists_any` and `jsonb_exists_all` functions.
- the `jsonb_contains` and `jsonb_contained` functions.
- the `jsonb_build_object`, `jsonb_agg` and `jsonb_array_length` functions,
  and the `json_build_object` and `json_agg` functions.

The path or key of `#>`, `#>>`, `?`, `?|`, `?&` and of the matching functions
must be a constant or a bound parameter. In a cold write, the path or key must
be a constant. A path can hold at most eight negative, signed or zero-padded
index elements, such as `-1`, `+1` or `01`. The key or index of `->` and `->>`
must be a constant; a bound parameter in that position fails with an error
from pg_duckdb.

The results match PostgreSQL's, with the following differences:

- The `->>` and `#>>` operators return a container in DuckDB's compact text,
  such as `{"b":"c"}`.
- An extracted number is in DuckDB's form, such as `1.5` for `1.50`.
- The `@>` and `<@` operators never match an integer against the same value
  written as a decimal; a stored `{"p": 10.0}` does not contain `{"p": 10}`.

ColdFront refuses the other PostgreSQL operators and functions that take a
`jsonb` value, with an error that names the operator or function. Examples
include `||`, `-`, `#-`, `jsonb_typeof`, `jsonb_set`, `jsonb_path_*`,
`jsonb_each`, `jsonb_object_keys`, and a cast of `jsonb` to a number or
`boolean`. ColdFront also refuses a `jsonb_build_object` that repeats a key
when a value before the last one is not a constant. A function that DuckDB
lacks and that ColdFront does not check, such as `to_jsonb`,
`jsonb_build_array` or `jsonb_object_agg`, fails with an error from DuckDB.

### Comparing `jsonb` Values

The `=` and `<>` operators, `IS DISTINCT FROM`, `NULLIF`, an `IN` list,
`IN (SELECT ...)` and a simple `CASE` return PostgreSQL's answers, with two
differences:

- Two numbers that differ only in scale, such as `1` and `1.0`, compare as
  unequal.
- Two decimals that differ only beyond double precision compare as equal when
  one side is an extracted value, such as the result of `->`.

DuckDB does not sort the keys of an object, where `jsonb` does. ColdFront
therefore compares only a value whose keys are in `jsonb` order. Each side of
a comparison must be one of the following values:

- a `jsonb` column of a table or of a tiered or decoupled view.
- a constant or a parameter.
- a value that the `->` or `#>` operator extracts from one of those values.
- a `CASE` or `COALESCE` that picks one of those values.

A join, a sub-select or a common table expression (CTE) can supply any of
those values, unless the sub-select or CTE is a set operation such as
`UNION ALL`. ColdFront refuses the comparison of any other value with an
error. The refused values include:

- a `::jsonb` cast of text or of a `json` column.
- the result of `jsonb_build_object` or `jsonb_agg`.
- the result of `NULLIF`, when another comparison takes that result.

To compare a column with a built value that does not depend on a row, pass
that value as a constant or a parameter.

ColdFront also refuses the following comparisons:

- the `=`, `<>` or `IS DISTINCT FROM` operator on an array or a row that holds
  `jsonb`; compare the `jsonb` values one by one.
- a join that names a `jsonb` column in `USING`, and a `NATURAL` join over
  one; write the join condition with `ON`.
- `IN (SELECT ...)` over a `UNION` or a `VALUES` list.
- `IN (SELECT ...)` whose sub-select groups or de-duplicates the compared
  column and has a `HAVING` or an `ORDER BY`.
- a row comparison, such as `(id, doc) IN (SELECT ...)`.
- `= ANY` of a `jsonb[]` value.
- another `jsonb` operator, such as `@>`, under `ANY` or `ALL`.
- an `IN` list whose operand is volatile, such as one that calls `random()`.

### Grouping `jsonb` Values

DuckDB groups `jsonb` values by their text, and writes a value that DuckDB
computes in another text than an equal stored value. ColdFront therefore
accepts only a stored value as a `jsonb` grouping key. The rule applies to
`DISTINCT`, `GROUP BY`, `PARTITION BY`, a `DISTINCT` aggregate, and the
`UNION`, `INTERSECT` and `EXCEPT` set operations. A stored value is one of the
following:

- a `jsonb` column, also through a join or a sub-select.
- a constant or a parameter.
- a `CASE` or `COALESCE` that picks one of those.

ColdFront refuses any other key with an error that names the grouping. The
refused keys include:

- a value that the statement computes, such as `data -> 'k'` or a
  `jsonb_build_object`; group by text instead, such as `data ->> 'k'`.
- a column of a CTE or of a set operation.
- an array or a row that holds `jsonb`.

Two numbers that differ only in scale, such as `1` and `1.0`, fall in separate
groups.

### Ordering `jsonb` Values

DuckDB would order `jsonb` values by their text, so ColdFront refuses every
ordering of a `jsonb` value. The refusal also covers an array, a row or a
domain that holds `jsonb`. The refused orderings include:

- an `ORDER BY` at any level, in a window or in an aggregate.
- the `<`, `<=`, `>` and `>=` operators.
- `GREATEST`, `LEAST`, `min` and `max`.
- a row comparison.

### Writing `jsonb` Values to the Cold Tier

A cold write stores only the text PostgreSQL renders. The value that a cold
`INSERT`, `UPDATE` or `MERGE` assigns to a `jsonb` column must therefore be
one of the following:

- a constant or a `jsonb` parameter.
- a `jsonb` column of a table or of a tiered or decoupled view.
- a `CASE` or `COALESCE` that picks one of those.

ColdFront refuses any other value, such as `jsonb_build_object('a', 1)`,
`data || '{"seen": true}'` or a `::jsonb` cast of text, with an error that
names the column. An `UPDATE` of the hot tier and a tiered `INSERT` accept any
value.

DuckDB also evaluates the condition of a cold `UPDATE`, `DELETE` or `MERGE`,
and the source of a decoupled `INSERT`. Every rule of this section applies to
those conditions and sources. A cold write therefore changes the rows that a
read with the same condition returns.

ColdFront refuses an `ALTER TABLE` that changes a column of a tiered or
decoupled table to `jsonb`, because the cold rows keep the text they were
written in. ColdFront also refuses `jsonb` for a JSON column of an adopted
table; see
[Adopting a Table That Already Exists in the Catalog](usage_decoupled.md#adopting-a-table-that-already-exists-in-the-catalog).

### Running a Read in PostgreSQL

PostgreSQL runs a read itself, with full `jsonb` support and none of the
limits in this section, in the following cases:

- A `SELECT` reads a tiered view directly, with no join, CTE or sub-query, and
  its `WHERE` clause provably restricts the read to the hot tier.
- A tiered view has no cold tier yet, before the first archive pass of the
  table. Such a read still runs in DuckDB when the read uses an operator or
  function that ColdFront rewrites for DuckDB, such as `?` or `date_bin`.

Ordinary PostgreSQL tables and the hot partition table keep full `jsonb`
support.

## Calling Functions and Binding Parameters in a Cold Read

The following rules apply to function calls and bound parameters in a read
that DuckDB runs:

- The `date_bin` function runs as DuckDB's `time_bucket`, which agrees with
  `date_bin` on every fixed-width bucket.
- The `pg_typeof` function returns the name of the PostgreSQL type as `text`.
  Compare `pg_typeof(x)::text` with a string such as `'integer'`; a `regtype`
  cast fails in DuckDB. A read that PostgreSQL runs itself returns the
  `regtype` that `pg_typeof` returns on a table.
- ColdFront refuses `pg_typeof` over a set-returning expression, such as
  `pg_typeof(generate_series(1, 2))`.
- Bound parameters work, whether from a prepared statement, a driver's
  extended protocol or a PL/pgSQL variable.

ColdFront plans a read on every execution when the read binds one of the
following:

- a `jsonb` parameter.
- a parameter in an operand of `#>`, `#>>`, `?`, `?|`, `?&`, `@>` or `<@`.
- a parameter that is a direct argument of `date_bin` or of a DuckDB function,
  such as the width or the origin of a bucket.
- a parameter in an argument of a table function, such as `generate_series`.

Under `plan_cache_mode = force_generic_plan`, such a read fails with
`only works with DuckDB execution`. A read that binds its parameters
elsewhere, such as `ts > $1`, keeps a cached generic plan.

## Supported Array Types

ColdFront stores a one-dimensional array of a supported type as an Iceberg
list of that type. The following table shows how ColdFront stores each array
type and how the view reads the array back:

| PG type | Iceberg/Parquet storage | Reads back as |
|---|---|---|
| `bigint[]`, `integer[]`, `real[]`, `double precision[]`, `boolean[]`, `date[]`, `time[]`, `timestamp[]`, `uuid[]`, `bytea[]`, `numeric(P,S)[]` | A list of the element's storage type. | The same type. |
| `smallint[]` | A list of `INTEGER`. | `integer[]`, as a `smallint` column reads as `integer`. |
| `text[]` | A list of `VARCHAR`. | `text[]`. |
| `varchar(N)[]`, `char(N)[]` | A list of `VARCHAR`. | `character varying[]`, with `char(N)` elements unpadded. |

ColdFront refuses the following arrays when you register a tiered table or
create a decoupled table, with an error that names the column:

- `timestamptz[]`, because pg_duckdb cannot read a `timestamptz[]` column of a
  PostgreSQL table, and the hot tier of a tiered table is one; store
  `timestamp[]` in UTC instead.
- `jsonb[]`, `json[]` and `interval[]`, because an array element does not get
  the cast that reads those types back from text.
- arrays of `vector` or `halfvec`, because ColdFront stores a vector as a
  list, and stores an array as a list of scalar values.

An Iceberg list has one dimension and numbers its elements from 1. ColdFront
therefore refuses an array with more than one dimension, or with a lower bound
other than 1, such as `'[0:2]={1,2,3}'`. The following rules apply to such an
array:

- The check constraint of the hot table refuses the array when a statement
  writes the array.
- A tiered `INSERT` to the cold tier refuses the array with an error that
  names the column.
- A bound parameter or a brace literal in a cold write fails with an error
  that names no column.
- A write that reads the array from a PostgreSQL table stores the array
  renumbered from 1 instead.

A tiered table with a column declared with more than one dimension, such as
`integer[][]`, passes registration. The first archive pass refuses the column,
because pg_duckdb reads a column by the declared dimensions. A decoupled table
refuses such a column when you create the table.

Spell the array type of a decoupled table as the element type followed by
`[]`, such as `integer[]`; ColdFront refuses the spellings `integer[3]` and
`integer ARRAY`. `ALTER TABLE ... ADD COLUMN` cannot add an array column to a
tiered table, because duckdb-iceberg does not add a nested column to an
Iceberg table.

A write accepts an array as an `ARRAY[...]` constructor, as a brace literal
such as `'{a,b}'`, or as a bound parameter. A tiered `INSERT` runs the source
of the statement in PostgreSQL. A cold `UPDATE` and a decoupled `INSERT` run
in DuckDB, which does not read the brace literal of PostgreSQL. ColdFront
therefore rewrites a brace literal in such a write into a form that DuckDB
reads. A `COPY` into a decoupled view writes every array as a brace literal,
which ColdFront rewrites the same way. ColdFront refuses a `numeric` array
constant, as a brace literal or `ARRAY[...]`, whose elements need more than 38
digits together, because DuckDB would round an element to fit one decimal
type. A `COPY` into a tiered view is a tiered
`INSERT`, so PostgreSQL reads the brace literal.

Reads through a view run in DuckDB once the table has a cold tier. The
following array operations work in such a read:

- `x = ANY(arr)`, `arr @> ARRAY[...]` and `arr && ARRAY[...]`.
- subscripts and slices, which count from 1, such as `arr[1]` and `arr[1:2]`.
- `array_length(arr, 1)` and `unnest(arr)`.

A brace literal and a bound array parameter fail in such a read, as both do
for a vector. The `cardinality()` function also fails, because DuckDB defines
`cardinality()` for maps only.
