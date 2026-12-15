/* coldfront extension upgrade 1.0 -> 1.1
 *
 * The SQL of ColdFront 1.0.0 (coldfront--1.0.sql, unchanged since that
 * release) to 1.1: a cold write reads the rows of a WITH entry that
 * PostgreSQL ran (_cold_entry_sql, and grant_app_access's allow-list), and a
 * clustered table cuts DuckDB's row groups at its pruning granule
 * (_vec_layout_props). CREATE EXTENSION runs coldfront--1.0.sql and then this
 * script, so a new database and an upgraded one hold the same definitions.
 */
\echo Use "ALTER EXTENSION coldfront UPDATE" to load this file. \quit

-- coldfront._cold_entry_sql: the body a cold write's DuckDB statement gives a
-- WITH entry that PostgreSQL ran, in place of the entry's own. p_rows are the
-- rows the entry returned, each the _canonical_jsonb of the row with its columns
-- projected as the sink projects a cold row's and keyed c1, c2, ...; each value
-- is rendered as the sink renders one of its p_types, cast to its DuckDB type
-- (p_casts) and named p_names. The leading row, which the filter drops, keeps
-- the VALUES list valid when the entry returned no rows.
CREATE FUNCTION coldfront._cold_entry_sql(
    p_rows jsonb[], p_types text[], p_casts text[], p_names text[]
) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT format('SELECT %s FROM (VALUES (%s, false)%s) AS cf_v(%s, cf_row) WHERE cf_row',
                  string_agg(format('CAST(cf_c%s AS %s) AS "%s"', i, p_casts[i],
                                    replace(p_names[i], '"', '""')), ', ' ORDER BY i),
                  string_agg('NULL', ', '),
                  (SELECT coalesce(string_agg(
                              ', (' || (SELECT string_agg(coalesce(coldfront._render_cold_value(r ->> ('c' || j), p_types[j]), 'NULL'),
                                                          ', ' ORDER BY j)
                                          FROM generate_subscripts(p_types, 1) AS j) || ', true)', ''), '')
                     FROM unnest(p_rows) AS r),
                  string_agg('cf_c' || i, ', ' ORDER BY i))
      FROM generate_subscripts(p_types, 1) AS i;
$$;

-- grant_app_access(target_role) — ONE-CALL onboarding for a NON-superuser app
-- role. Grants exactly the minimal privileges the transparent cold path needs
-- and nothing more: duckdb.postgres_role membership (DuckDB execution), USAGE on
-- coldfront + every schema holding a registered view, SELECT on the registry,
-- DML on the dual-write anchor + every registered tiered/decoupled view, and
-- EXECUTE on the runtime cold-path functions. No server-file roles, no
-- superuser, no admin/DDL functions (set_storage_secret, create_iceberg_table,
-- the *_tiered_view DDL helpers, grant_app_access itself) — those stay
-- operator-only. Idempotent; re-run after registering new tables to extend
-- coverage. Schema/view/sequence lists are DERIVED from the registry (never
-- hardcoded); the function-EXECUTE list is an explicit allow-list mirroring the
-- runtime callsites in coldfront.c (ensure_attached/ensure_pg_attached via SPI,
-- _exec_iceberg_with_claim/_cold_sink emitted into rewrites,
-- _enqueue_release + the R-A bakery _claim_iceberg_lock on the cold-write
-- path). Allow-list = fail safe: a missing entry breaks the app path loudly
-- (the journey's story_app_privilege + ci/ops.sh check 3 are the tripwires), it
-- never silently over-grants.
--
-- Spock mesh: CREATE ROLE and these GRANTs replicate via Spock DDL, so create the
-- app role + run this ONCE on any one node — both propagate to the whole mesh.
-- Do NOT repeat per-node (a repeated CREATE ROLE is a harmless local error).
--
-- SECURITY INVOKER + EXECUTE revoked from PUBLIC: only an operator/superuser may
-- run it, so an app role can never self-grant (that would be an escalation).
CREATE OR REPLACE FUNCTION coldfront.grant_app_access(target_role regrole)
RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  duckrole text := current_setting('duckdb.postgres_role', true);
  tgt      text := target_role::text;     -- regrole::text is an already-quoted identifier
  r        record;
BEGIN
  IF duckrole IS NULL OR duckrole = '' THEN
    RAISE EXCEPTION 'duckdb.postgres_role is unset; set it in postgresql.conf and re-run (without it only superusers can run DuckDB, so no non-superuser cold path exists)';
  END IF;

  -- DuckDB execution: pg_duckdb gates on membership of duckdb.postgres_role.
  EXECUTE format('GRANT %I TO %s', duckrole, tgt);

  -- _cross_tier_move reads Iceberg through DuckDB inside a function, which
  -- pg_duckdb allows only under this parameter, and pg_duckdb defines it
  -- superuser-only. The app role runs that move under its own privileges, so it
  -- needs to set the parameter itself. Narrower than it looks: the deployment
  -- config GUCs stay superuser-only, so this cannot redirect the elevated ATTACH.
  EXECUTE format(
    'GRANT SET ON PARAMETER duckdb.unsafe_allow_execution_inside_functions TO %s', tgt);

  -- coldfront schema + registry read + the dual-write anchor table.
  EXECUTE format('GRANT USAGE ON SCHEMA coldfront TO %s', tgt);
  EXECUTE format('GRANT SELECT ON coldfront.tiered_views, coldfront.archive_watermark, coldfront.vector_config TO %s', tgt);
  EXECUTE format('GRANT SELECT, UPDATE ON coldfront._dummy_dml_target TO %s', tgt);

  -- EXECUTE on the runtime cold-path functions only (allow-list mirrors coldfront.c).
  FOR r IN
    SELECT p.oid::regprocedure AS sig
    FROM pg_proc p
    WHERE p.pronamespace = 'coldfront'::regnamespace
      AND p.proname IN ('ensure_attached', 'ensure_pg_attached', 'ensure_stream_attached',
                        '_exec_iceberg_with_claim', '_exec_dual_cold',
                        -- the tiered INSERT's cold stream, its snapshot and its execution-time check
                        '_tiered_cold_stream', '_stream_snapshot', '_written_in_xact',
                        -- the tiered INSERT's cold sink, its statement and its row renderer
                        '_cold_sink', '_cold_sink_step', '_cold_sink_final',
                        '_cold_sink_sql', '_cold_row_literal',
                        -- the rows of a WITH entry a cold write reads
                        '_cold_entry_sql',
                        -- the canonical text of a value another session or DuckDB reads
                        '_canonical_text', '_canonical_jsonb',
                        -- an array column's shape check in that INSERT, and an
                        -- array parameter's renderer in a cold write
                        '_cold_list', '_render_cold_param',
                        -- the hot MERGE's per-row cutoff guard on INSERT actions
                        '_hot_only',
                        -- cross-tier move: the hook rewrites a partition-column
                        -- UPDATE to SELECT _cross_tier_move(...), which serialises
                        -- cold rows via _move_row_literal.
                        '_cross_tier_move', '_move_row_literal', '_move_pg_row_literal',
                        '_enqueue_release', '_enqueue_claim',
                        -- a clustered write's generation, pinned at staging and checked at commit
                        '_pin_claim_generation', '_verify_claim_generation', '_generation_fingerprint',
                        '_vec_generation_var',
                        -- cold-write preconditions + serializer gate wrappers (the
                        -- standby refusal, the armed-predicate, the Spock-without-
                        -- bakery refusal, the claim-or-advisory acquire); app-role
                        -- cold paths call these SECURITY INVOKER wrappers, which
                        -- delegate to the DEFINER primitives below.
                        '_reject_on_standby', '_bakery_armed', '_refuse_spock_without_bakery',
                        '_take_iceberg_claim',
                        -- R-A bakery coordination (mesh cold writes); SECURITY
                        -- DEFINER, so the app role just needs EXECUTE — the
                        -- spock/loopback/pg_stat_replication access happens as owner.
                        '_claim_iceberg_lock')
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %s', r.sig::text, tgt);
  END LOOP;

  -- USAGE on each schema holding a registered view + DML on the views themselves,
  -- AND on the hot heap behind a tiered view. pg_duckdb's custom scan checks the
  -- INVOKER's privilege on the underlying hot table (not the view owner's), so a
  -- tiered read/write touching the hot tier needs DML on hot_table too — granting
  -- the view alone yields "permission denied for table <hot_table>". Iceberg-only
  -- (decoupled) rows have no hot heap (hot_table NULL), so they are skipped.
  -- hot_table is a ready-to-use (possibly schema-qualified, possibly quoted)
  -- relation reference, so it is substituted with %s, not %I.
  FOR r IN SELECT DISTINCT schema_name FROM coldfront.tiered_views LOOP
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %s', r.schema_name, tgt);
  END LOOP;
  FOR r IN SELECT schema_name, relname, hot_table, is_iceberg_only FROM coldfront.tiered_views LOOP
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I.%I TO %s',
                   r.schema_name, r.relname, tgt);
    IF NOT r.is_iceberg_only AND r.hot_table IS NOT NULL AND r.hot_table <> '' THEN
      EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO %s', r.hot_table, tgt);
    END IF;
  END LOOP;

  -- USAGE on the IDENTITY/serial sequences behind tiered hot tables: the cold
  -- INSERT rewrite calls nextval() on it AS THE INVOKER for each cold row, so
  -- the app role needs USAGE on it. Derived from
  -- pg_depend (sequences owned-by 'a'/'i' of each registered hot table) — not
  -- hardcoded; to_regclass tolerates NULL/iceberg-only hot_table (-> no row).
  FOR r IN
    SELECT DISTINCT d.objid::regclass AS seq
    FROM coldfront.tiered_views tv
    JOIN pg_depend d ON d.refobjid = to_regclass(tv.hot_table) AND d.deptype IN ('a','i')
    JOIN pg_class s ON s.oid = d.objid AND s.relkind = 'S'
    WHERE NOT tv.is_iceberg_only
  LOOP
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO %s', r.seq, tgt);
  END LOOP;
END;
$$;
REVOKE EXECUTE ON FUNCTION coldfront.grant_app_access(regrole) FROM PUBLIC;

-- A role grant_app_access granted before this version gets EXECUTE on the
-- function the allow-list gained, as running it again would give.
DO $$
DECLARE
  r record;
BEGIN
  FOR r IN
    SELECT DISTINCT a.grantee::regrole AS role
      FROM pg_proc p, aclexplode(p.proacl) a
     WHERE p.pronamespace = 'coldfront'::regnamespace AND p.proname = '_cold_row_literal'
       AND a.privilege_type = 'EXECUTE' AND a.grantee <> 0 AND a.grantee <> p.proowner
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION coldfront._cold_entry_sql(jsonb[], text[], text[], text[]) TO %s', r.role);
  END LOOP;
END $$;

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
