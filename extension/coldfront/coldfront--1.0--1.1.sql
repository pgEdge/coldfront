/* coldfront extension upgrade 1.0 -> 1.1
 *
 * The SQL of ColdFront 1.0.0 (coldfront--1.0.sql, unchanged since that
 * release) to 1.1: a clustered table cuts DuckDB's row groups at its pruning
 * granule (_vec_layout_props), and a cross-tier move takes its claim before
 * its first read of the cold table (_cross_tier_move). CREATE EXTENSION runs
 * coldfront--1.0.sql and then this script, so a new database and an upgraded
 * one hold the same definitions.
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

-- coldfront._cross_tier_move, as coldfront--1.0.sql describes it, with its one
-- claim taken before its first read of the cold table, the partition-coverage
-- check. duckdb-iceberg f979b5b2 keeps a table for the rest of a transaction
-- as the transaction first read it, and refuses a DELETE of rows read from a
-- table another commit has since replaced. A move that read the table and
-- then waited for another cold writer's claim would delete from the table as
-- it was before that writer committed, and fail at COMMIT.
CREATE OR REPLACE FUNCTION coldfront._cross_tier_move(
    p_view_schema text, p_view_name text, p_where text, p_newpc text, p_cold_where text
) RETURNS void
LANGUAGE plpgsql AS $fn$
DECLARE
    v_hot_table   text;
    v_iceberg     text;
    v_partcol     text;
    v_cutoff      timestamptz;
    v_hot_schema  text;
    v_hot_relname text;
    v_cut_lit     text;          -- 'YYYY-…'::timestamptz of the cutoff
    v_pc          text;          -- quoted partition column
    v_cols        text;          -- heap col list (all live cols), quoted
    v_cold_read   text;          -- cold read projection: r[col]::cast AS col
    v_moved       text;          -- a captured row's columns, a json or jsonb one as its text
    v_has_ident   boolean;
    v_inner       text;          -- "SELECT v_cold_read FROM duckdb.query(...) AS t(r) WHERE r[pc] < cut"
    full_cols     text[];
    full_types    text[];
    pk_names      text[];
    pk_types      text[];          -- Iceberg storage type per PK column (for DELETE casts)
    v_pk_list     text;
    cur           refcursor;
    rec           record;
    payload       jsonb;
    pk_lit        text;
    ins_arr       text[] := '{}'; -- cold-destined Iceberg VALUES tuples (DuckDB literals)
    heap_arr      text[] := '{}'; -- cold→hot heap VALUES tuples (PG literals)
    del_arr       text[] := '{}'; -- OLD primary-key tuples to DELETE from Iceberg
    cold_sql      text := '';
    v_targets     timestamptz[];
    v_hot_targets timestamptz[];
    v_uncovered   bigint;
    v_caller      text[] := ARRAY[current_setting('DateStyle'), current_setting('IntervalStyle'),
                                  current_setting('extra_float_digits')];
BEGIN
    -- The hook rewrite that reaches here is a bare SELECT, which PG's read-only
    -- check passes, and the heap legs below run before the cold write's own
    -- guard would, so the standby is refused here first.
    PERFORM coldfront._reject_on_standby('move rows across tiers (Iceberg write)');
    SET LOCAL duckdb.unsafe_allow_execution_inside_functions = on;
    SET LOCAL duckdb.unsafe_allow_mixed_transactions = on;
    SET LOCAL bytea_output = 'hex';

    SELECT tv.hot_table, tv.iceberg_table, tv.partition_col, aw.cutoff_time
    INTO v_hot_table, v_iceberg, v_partcol, v_cutoff
    FROM coldfront.tiered_views tv
    LEFT JOIN coldfront.archive_watermark aw ON aw.schema_name = p_view_schema AND aw.table_name = p_view_name
    WHERE tv.schema_name = p_view_schema AND tv.relname = p_view_name;
    IF v_hot_table IS NULL OR v_cutoff IS NULL THEN
        RAISE EXCEPTION 'coldfront: cross-tier move on %.% requires a tiered view with a cutoff',
            p_view_schema, p_view_name;
    END IF;

    v_hot_schema  := (parse_ident(v_hot_table))[1];
    v_hot_relname := (parse_ident(v_hot_table))[2];
    v_pc          := quote_ident(v_partcol);
    v_cut_lit     := quote_literal(to_char(v_cutoff AT TIME ZONE 'UTC',
                                           'YYYY-MM-DD HH24:MI:SS.US+00')) || '::timestamptz';

    -- All live heap columns in attnum order — names, types, and whether any is an
    -- identity column — in ONE catalog scan. v_cols (quoted list) and v_cold_read
    -- (the cold read projection r[col]::cast AS col) derive from the
    -- arrays, mirroring _rebuild_tiered_view's casts (one source of truth via
    -- _iceberg_view_cast_type / _iceberg_storage_type; view cast, else storage).
    -- v_moved is the list a moved row is captured through: a json or jsonb
    -- column as its text, which _canonical_jsonb then holds as one string.
    SELECT array_agg(a.attname ORDER BY a.attnum),
           array_agg(format_type(a.atttypid, a.atttypmod) ORDER BY a.attnum),
           bool_or(a.attidentity <> '')
    INTO full_cols, full_types, v_has_ident
    FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
    JOIN pg_namespace nn ON nn.oid = c.relnamespace
    WHERE nn.nspname = v_hot_schema AND c.relname = v_hot_relname
      AND a.attnum > 0 AND NOT a.attisdropped
      AND NOT coldfront._is_vec_companion(a.attname, a.attgenerated);
    SELECT string_agg(quote_ident(col), ', ' ORDER BY ord),
           string_agg(format('r[%L]::%s AS %I', col,
                             COALESCE(NULLIF(coldfront._iceberg_view_cast_type(typ), ''),
                                      coldfront._iceberg_storage_type(typ)), col),
                      ', ' ORDER BY ord),
           string_agg(CASE WHEN typ IN ('json', 'jsonb') THEN format('%1$I::text AS %1$I', col)
                           ELSE quote_ident(col) END, ', ' ORDER BY ord)
    INTO v_cols, v_cold_read, v_moved
    FROM unnest(full_cols, full_types) WITH ORDINALITY AS u(col, typ, ord);
    SELECT array_agg(a.attname ORDER BY x.ord),
           array_agg(coldfront._iceberg_storage_type(format_type(a.atttypid, a.atttypmod)) ORDER BY x.ord)
    INTO pk_names, pk_types
    FROM pg_index idx JOIN pg_class c ON c.oid = idx.indrelid
    JOIN pg_namespace nn ON nn.oid = c.relnamespace
    JOIN unnest(idx.indkey) WITH ORDINALITY AS x(attnum, ord) ON true
    JOIN pg_attribute a ON a.attrelid = idx.indrelid AND a.attnum = x.attnum
    WHERE nn.nspname = v_hot_schema AND c.relname = v_hot_relname AND idx.indisprimary;
    IF pk_names IS NULL THEN
        RAISE EXCEPTION 'coldfront: cross-tier move on view "%" requires a primary key on the hot table', p_view_name;
    END IF;
    SELECT string_agg(quote_ident(nm), ', ' ORDER BY ord) INTO v_pk_list
    FROM unnest(pk_names) WITH ORDINALITY AS u(nm, ord);

    v_inner := format('SELECT %s FROM duckdb.query(%L) AS t(r) WHERE r[%L] < %s',
                      v_cold_read, format('SELECT * FROM %s', v_iceberg), v_partcol, v_cut_lit);
    PERFORM coldfront.ensure_attached();
    IF coldfront._types_have_vector(full_types) THEN
        PERFORM coldfront.ensure_pg_attached();
    END IF;

    -- One claim for the whole move, taken before the first read of the cold
    -- table, so every read below and the write see the table no other cold
    -- writer or compaction changes; _exec_iceberg_with_claim below finds it
    -- held.
    PERFORM coldfront._take_iceberg_claim(v_iceberg);

    -- Reject a cold→hot target with no covering hot partition, naming the VIEW
    -- (never the internal heap name): the heap is RANGE-partitioned with no default
    -- partition, so a row LANDING hot (cold→hot, or stay-hot whose new ts crosses a
    -- hot-partition boundary) would otherwise raise PG's "no partition of relation
    -- _events". Collect the distinct new-ts values of all hot-landing rows from both
    -- tiers (cold through DuckDB, hot via the heap) kept in SEPARATE queries so
    -- one never mixes the DuckDB read with pg_catalog (which pg_duckdb cannot
    -- read), then check coverage against pg_inherits leaf bounds (split_part on the
    -- single-key FOR VALUES FROM ('lo') TO ('hi') rendering; no regex).
    EXECUTE format(
        'SELECT array_agg(DISTINCT (%6$s)::timestamptz) FROM %1$I.%2$I WHERE (%5$s) AND %3$s >= %4$s AND (%6$s) >= %4$s',
        v_hot_schema, v_hot_relname, v_pc, v_cut_lit, p_where, p_newpc) INTO v_hot_targets;
    PERFORM set_config('DateStyle', 'ISO, YMD', true), set_config('IntervalStyle', 'postgres_verbose', true),
            set_config('extra_float_digits', '3', true);
    EXECUTE format(
        'SELECT array_agg(DISTINCT (%2$s)::timestamptz) FROM ( %1$s ) s WHERE (%3$s) AND (%2$s) >= %4$s',
        v_inner, p_newpc, p_cold_where, v_cut_lit) INTO v_targets;
    v_targets := COALESCE(v_targets, '{}'::timestamptz[]) || COALESCE(v_hot_targets, '{}'::timestamptz[]);
    IF array_length(v_targets, 1) > 0 THEN
        SELECT count(*) INTO v_uncovered
        FROM unnest(v_targets) AS tv
        WHERE NOT EXISTS (
            SELECT 1 FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid,
            LATERAL pg_get_expr(c.relpartbound, c.oid) AS b
            WHERE i.inhparent = format('%I.%I', v_hot_schema, v_hot_relname)::regclass
              AND b LIKE 'FOR VALUES FROM %'
              AND tv >= split_part(b, '''', 2)::timestamptz
              AND tv <  split_part(b, '''', 4)::timestamptz);
        IF v_uncovered > 0 THEN
            RAISE EXCEPTION 'coldfront: cross-tier move on view "%" targets a hot partition that does not exist',
                p_view_name
                USING HINT = 'The new partition-column value falls outside the pre-made hot partitions; create the covering partition first, or choose a value within an existing one.';
        END IF;
    END IF;

    -- ── Capture the moved rows by VALUE (no DuckDB read in any modifying stmt) ──
    -- Affected COLD rows are read with a SELECT cursor over the catalog read (a
    -- pure read, which pg_duckdb runs in DuckDB; a modifying INSERT … FROM that
    -- read would trip pg_duckdb's "cannot modify a Postgres table" path). Each
    -- affected cold row is DELETEd from Iceberg by its OLD pk; rows staying cold are
    -- re-added to Iceberg with the new ts; rows crossing to hot are added to the
    -- heap. cf_new_ts is computed in the cursor so e is evaluated once per row.
    OPEN cur FOR EXECUTE format(
        'SELECT %4$s, (%2$s) AS cf_new_ts FROM ( %1$s ) s WHERE (%3$s)',
        v_inner, p_newpc, p_cold_where, v_moved);
    LOOP
        FETCH cur INTO rec;
        EXIT WHEN NOT FOUND;
        payload := coldfront._canonical_jsonb(rec);
        -- OLD primary key, each part cast to its Iceberg storage type so DuckDB's
        -- row IN matches the typed columns (a bare string literal would not coerce).
        SELECT string_agg(quote_literal(payload->>nm) || '::' || typ, ', ' ORDER BY ord)
        INTO pk_lit
        FROM unnest(pk_names, pk_types) WITH ORDINALITY AS u(nm, typ, ord);
        del_arr := del_arr || ('(' || pk_lit || ')');

        IF (payload->>'cf_new_ts')::timestamptz < v_cutoff THEN
            -- stay-cold: re-add to Iceberg (DuckDB literal tuple).
            ins_arr := ins_arr || ('(' || coldfront._move_row_literal(payload, full_cols, full_types, v_partcol,
                                                              p_view_schema, p_view_name) || ')');
        ELSE
            -- cold→hot: add to the heap (PG literal tuple, partition column = e).
            heap_arr := heap_arr || ('(' || coldfront._move_pg_row_literal(payload, full_cols, full_types, v_partcol) || ')');
        END IF;
    END LOOP;
    CLOSE cur;
    PERFORM set_config('DateStyle', v_caller[1], true), set_config('IntervalStyle', v_caller[2], true),
            set_config('extra_float_digits', v_caller[3], true);

    -- hot→cold: remove the crossing rows from the heap and capture them for the
    -- Iceberg insert in ONE atomic DELETE ... RETURNING, so there is no
    -- read-then-delete window for a concurrent heap writer to race. cf_new_ts is
    -- computed over the deleted row, exactly as the cold cursor above does.
    FOR rec IN EXECUTE format(
        'DELETE FROM %1$I.%2$I h WHERE (%5$s) AND %3$s >= %4$s AND (%6$s) < %4$s RETURNING %7$s, (%6$s) AS cf_new_ts',
        v_hot_schema, v_hot_relname, v_pc, v_cut_lit, p_where, p_newpc, v_moved)
    LOOP
        payload := coldfront._canonical_jsonb(rec);
        ins_arr := ins_arr || ('(' || coldfront._move_row_literal(payload, full_cols, full_types, v_partcol,
                                                              p_view_schema, p_view_name) || ')');
    END LOOP;

    -- ── Hot heap (plain PG) ───────────────────────────────────────────────────
    -- stay-hot: in-place ts change. Runs BEFORE the cold→hot INSERT so a
    -- row-dependent new value (e.g. ts + interval) is never applied a second time
    -- to a row this same statement just inserted.
    EXECUTE format(
        'UPDATE %1$I.%2$I SET %3$s = (%6$s) WHERE (%5$s) AND %3$s >= %4$s AND (%6$s) >= %4$s',
        v_hot_schema, v_hot_relname, v_pc, v_cut_lit, p_where, p_newpc);
    -- cold→hot: INSERT the captured rows (carrying the existing identity).
    IF array_length(heap_arr, 1) > 0 THEN
        EXECUTE format('INSERT INTO %1$I.%2$I (%3$s) %4$s VALUES %5$s',
            v_hot_schema, v_hot_relname, v_cols,
            CASE WHEN v_has_ident THEN 'OVERRIDING SYSTEM VALUE' ELSE '' END,
            array_to_string(heap_arr, ', '));
    END IF;

    -- ── Cold tier: ONE statement (DELETE old keys + INSERT cold-destined) ────────
    IF array_length(del_arr, 1) > 0 THEN
        cold_sql := format('DELETE FROM %s WHERE (%s) IN (%s)', v_iceberg, v_pk_list, array_to_string(del_arr, ', '));
    END IF;
    IF array_length(ins_arr, 1) > 0 THEN
        IF cold_sql <> '' THEN cold_sql := cold_sql || '; '; END IF;
        cold_sql := cold_sql || format('INSERT INTO %s VALUES %s', v_iceberg, array_to_string(ins_arr, ', '));
    END IF;
    IF cold_sql <> '' THEN
        PERFORM coldfront._exec_iceberg_with_claim(v_iceberg, cold_sql);
    END IF;
END;
$fn$;
