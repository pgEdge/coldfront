/* coldfront extension upgrade 1.0 -> 1.1
 *
 * The SQL of ColdFront 1.0.0 (coldfront--1.0.sql, unchanged since that
 * release) to 1.1: a clustered table cuts DuckDB's row groups at its pruning
 * granule (_vec_layout_props). CREATE EXTENSION runs coldfront--1.0.sql and
 * then this script, so a new database and an upgraded one hold the same
 * definitions.
 */
\echo Use "ALTER EXTENSION coldfront UPDATE" to load this file. \quit

-- The Iceberg table properties a clustered table is created with, as a CREATE
-- TABLE WITH clause, or '' for a table with no vector column.
--
-- Row groups are the pruning granularity, and the reader skips them on the cluster
-- column's statistics. The row count cuts them for both writers, each reading its
-- own property: iceberg-go write.parquet.row-group-limit, and duckdb-iceberg
-- write.parquet.row-group-size, without which it cuts a group at 128 MB. A
-- DuckDB write orders its rows by cluster, so its own groups prune before
-- compaction establishes the layout across files.
--
-- The file target is large because on object storage every file a query touches is
-- a billed round trip. A partitioned table is created without it: DuckDB refuses
-- the property on a partitioned table, and would not split its files by size
-- there anyway; the compactor takes its target from --target-size-mb, else from
-- this property, else 512 MiB. The sort key is the column a compaction rewrites a
-- partition in the order of.
--
-- Set at CREATE TABLE: the catalog takes properties there, and ColdFront never
-- alters them afterwards, so a table that predates its vector column keeps the
-- defaults.
CREATE OR REPLACE FUNCTION coldfront._vec_layout_props(p_sort_key text, p_partitioned boolean)
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT CASE WHEN p_sort_key IS NULL OR p_sort_key = '' THEN ''
                ELSE format(
                    ' WITH (%L=%L, %L=%L, %s%L=%L)',
                    'write.parquet.row-group-limit',      coldfront._vec_row_group_limit()::text,
                    'write.parquet.row-group-size',       coldfront._vec_row_group_limit()::text,
                    CASE WHEN p_partitioned THEN ''
                         ELSE format('%L=%L, ', 'write.target-file-size-bytes', '536870912') END,
                    'coldfront.sort-key',                 p_sort_key)
           END;
$$;
