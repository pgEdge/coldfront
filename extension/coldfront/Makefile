MODULE_big  = coldfront
OBJS        = src/coldfront.o

# Link libpq directly: the C XactCallback drains pending bakery releases
# via a libpq loopback connection (SPI is unsafe at XACT_EVENT_COMMIT/ABORT
# because the surrounding tx is finalizing). PGXS adds the server include
# path; we additionally need the client include path for libpq-fe.h.
PG_CONFIG  ?= pg_config
PG_CPPFLAGS = -I$(shell $(PG_CONFIG) --includedir)
SHLIB_LINK  = -lpq

EXTENSION   = coldfront
DATA        = coldfront--1.0.sql coldfront--0.1--1.0.sql coldfront--1.0--1.1.sql
REGRESS     = load_order update_unregistered_view update_heap_table \
              update_hot_via_view update_cold_via_view update_ambiguous_rejected \
              update_partition_key_blocked update_partition_key_move \
              returning_literal_in_where cast_literal_in_value \
              classify_between_in_or classify_now allow_mixed_writes mixed_write_cold_only_match cold_write_batch_size_guc \
              dollar_quote_in_value mixed_case_identifier \
              cast_in_dquoted_identifier cast_normalize bad_tablename cte_on_dml cte_on_insert \
              ddl_noop_unregistered ddl_block_drop ddl_block_truncate \
              ddl_alter_column ddl_alter_decoupled ddl_rename_table ddl_rename_view \
              ddl_partition_passthrough bakery_wraps_cold_writes \
              param_cold_via_plpgsql async_requires_patch \
              storage_secret_azure storage_secret_vended privilege_model definer_search_path \
              partition_config_interval self_join_rejected returning_cold_rejected \
              schema_collision drop_iceberg_table \
              read_date_bin read_json_builders read_param_fold registry_snapshot \
              type_map hot_guard adopt_type_map adopt_read_only adopt_iceberg_table \
              cold_write_json_agg cold_write_jsonb_form \
              vector_centroids vector_type_map vector_cold_render array_cold_render vector_param_render vector_ops vector_probe vector_status vector_multicolumn \
              duckdb_keyword_name partition_clause failed_txn_block tiered_insert_single_pass tiered_view_no_trigger copy_tiered_view param_in_subquery merge_on_view delete_without_where update_from_without_alias settings_registered ensure_replicated read_inner_product read_json_operators read_jsonb_type \
              async_write_before_claim tiered_insert_stream cold_render_canonical tiered_insert_isolation clustered_append_generation \
              whitespace_in_value extract_field_quoting create_iceberg_namespace
REGRESS_OPTS = --inputdir=test --outputdir=test

PG_CONFIG  ?= pg_config
PGXS       := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
