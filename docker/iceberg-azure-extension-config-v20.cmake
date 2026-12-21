# extension_config.cmake for the DuckDB 2.0.1 ColdFront build (Azure ADLS cold
# tier). Builds iceberg + avro + azure + postgres_scanner against one DuckDB
# (v2.0.1) so every .duckdb_extension file shares one ABI and loads in
# pg_duckdb 1.2.3. Each GIT_TAG is the one DuckDB v2.0.1 pins in
# .github/config/extensions/<name>.cmake.
#
# This config only selects which extensions to build; docker/Dockerfile.duckdb15-base
# applies ColdFront's duckdb-iceberg patches before the build, and places its
# postgres_scanner patches where APPLY_PATCHES reads them.
if (NOT EMSCRIPTEN)
duckdb_extension_load(avro
    GIT_URL https://github.com/duckdb/duckdb-avro
    GIT_TAG 4176191c961fe5c0763976b8b869e30ba0e93054
    SUBMODULES "third_party/avro-c"
    # DuckDB's own patches for this pin, from .github/patches/extensions/avro.
    APPLY_PATCHES)
duckdb_extension_load(azure
    GIT_URL https://github.com/duckdb/duckdb-azure
    GIT_TAG bf93a0af8f28fff67c0084c438d20124fd810948)
duckdb_extension_load(postgres_scanner
    GIT_URL https://github.com/duckdb/duckdb-postgres
    # The 'postgres' extension (pglocal write path: DuckDB reads PG tables to
    # stream into Iceberg). Built here so it is shipped in the image and never
    # downloaded at runtime: install_extension would block on the network.
    GIT_TAG 8b9d0bbe8de4c57fb90d9e2530f9ce39f8c4baf3
    SUBMODULES database-connector
    # ColdFront's patches, which the build places in
    # .github/patches/extensions/postgres_scanner.
    APPLY_PATCHES)
endif()

duckdb_extension_load(iceberg
    SOURCE_DIR ${CMAKE_CURRENT_LIST_DIR})
