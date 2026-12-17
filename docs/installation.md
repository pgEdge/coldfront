# Installing ColdFront

This guide details installing ColdFront with a pgEdge package or
building it from source. After installing ColdFront, see
[Configuring ColdFront](configuration.md) for detailed information about
setting up PostgreSQL, Lakekeeper, and ColdFront itself.

## Using a Package to Install ColdFront

pgEdge publishes ColdFront packages for PostgreSQL 16, 17, 18, and 19 in the
pgEdge Enterprise Postgres repository. The ColdFront packages provide
everything that a build from source requires you to install manually, so a
package installation needs no compiler, Go toolchain, or PostgreSQL development
headers. The packages install the compiled `coldfront` extension, the
`archiver`, `partitioner`, and `compactor` command-line tools, and the
Lakekeeper catalog. The extension package depends on pg_duckdb and ColdFront's
DuckDB extensions, so the package manager installs them as well. Both are
patched builds rather than the upstream releases; they include ColdFront's
patches to duckdb-iceberg, pg_duckdb, and DuckDB.
[Understanding ColdFront's DuckDB Stack](#understanding-coldfronts-duckdb-stack)
describes each patch and why ColdFront applies it.

The pgEdge Enterprise Postgres repository requires a certificate from pgEdge.
The pgEdge Enterprise Postgres documentation describes the complete package
installation, from configuring the repository through starting Lakekeeper, on
[Enterprise Linux](https://docs.pgedge.com/enterprise/el/components/coldfront/)
and on
[Debian and Ubuntu](https://docs.pgedge.com/enterprise/debian/components/coldfront/).

## Building ColdFront from Source on Bare Metal

Before you build ColdFront on bare metal, make sure that you have the
following:

- A PostgreSQL 16, 17, 18, or 19 server.
- `pg_config` and the PostgreSQL server development headers.
- The libpq client headers and library (`libpq-dev` or `libpq-devel`).
- `make` and `gcc`.
- Go 1.26.11 or later (pinned in
  [go.mod](https://github.com/pgEdge/ColdFront/blob/main/go.mod)), to build the
  archiver and the partitioner; `make build` produces `./bin/archiver` and
  `./bin/partitioner`.
- golangci-lint, to build the compactor with `make compactor`.

The source build needs no pgEdge packages and no repository certificate. A
single node runs on community PostgreSQL, such as the packages from the
[PostgreSQL Global Development Group (PGDG) repository](https://www.postgresql.org/download/linux/redhat/).
Distributed mode needs pgEdge's PostgreSQL build with Spock.

### Preparing pg_duckdb and the DuckDB Extensions

When the prerequisites are in place, start by building and installing pg_duckdb
on DuckDB 2.0.1 and the patched DuckDB extensions, with the patches that
[Understanding ColdFront's DuckDB Stack](#understanding-coldfronts-duckdb-stack)
describes. The following steps reproduce the compile steps in
[`docker/Dockerfile.duckdb15-base`](https://github.com/pgEdge/ColdFront/blob/main/docker/Dockerfile.duckdb15-base)
on a Rocky Linux 9 host running PostgreSQL 18; adjust the package names and the
PostgreSQL major version for your system.

1. Enable the CodeReady Builder (CRB) repository, which provides `ninja-build`,
   and install the build tools and libraries. On community PostgreSQL from the
   PGDG repository, install `postgresql18-devel` in place of
   `pgedge-postgresql18-devel`:

    ```bash
    sudo dnf config-manager --set-enabled crb
    sudo dnf install -y pgedge-postgresql18-devel gcc gcc-c++ make cmake \
      ninja-build git redhat-rpm-config openssl-devel libcurl-devel \
      lz4-devel zlib-devel libicu-devel pkgconf-pkg-config python3 \
      perl-IPC-Cmd perl-FindBin perl-Time-Piece flex bison autoconf \
      libtool zip unzip wget tar gcc-toolset-14-gcc \
      gcc-toolset-14-gcc-c++ gcc-toolset-14-libasan-devel \
      gcc-toolset-14-libubsan-devel
    export PATH=/usr/pgsql-18/bin:$PATH
    export PG_CONFIG=/usr/pgsql-18/bin/pg_config
    ```

    !!! hint

        DuckDB 2.0.1's httpfs extension needs libcurl 7.77 or later to
        compile. Run
        `curl-config --version` to check the installed version. On a system
        with an older version, the following script installs libcurl 8.12.0
        under `/usr/local`, leaving the system libcurl in place, and makes the
        newer version available to the build and to PostgreSQL:

        ```bash
        wget https://curl.se/download/curl-8.12.0.tar.gz
        tar xf curl-8.12.0.tar.gz && cd curl-8.12.0
        ./configure --with-openssl --prefix=/usr/local --disable-static \
          --without-libpsl --without-libssh2 --without-nghttp2 \
          --without-brotli --without-zstd
        make -j"$(nproc)" && sudo make install
        echo /usr/local/lib | sudo tee /etc/ld.so.conf.d/curl-local.conf
        sudo ldconfig
        export PATH=/usr/local/bin:$PATH
        export CMAKE_PREFIX_PATH=/usr/local
        cd ..
        ```

2. Clone the ColdFront repository, which holds the patch files in its `docker`
   directory, and set `COLDFRONT_SRC` to the location of the copy:

    ```bash
    git clone https://github.com/pgEdge/ColdFront "$HOME/coldfront"
    export COLDFRONT_SRC=$HOME/coldfront
    ```

3. Fetch pg_duckdb 1.2.3, apply ColdFront's `EXTRACT` field-quoting patch (see
   [Patching pg_duckdb](#patching-pg_duckdb)), and then build and install
   pg_duckdb:

    ```bash
    git clone https://github.com/duckdb/pg_duckdb && cd pg_duckdb
    git checkout b4ef0b46f024fddbf537d744bff7ebc73a497047
    git submodule update --init --recursive
    git apply "$COLDFRONT_SRC/docker/pg_duckdb-extract-field-quoting.patch" &&
      make -j"$(nproc)" with_llvm=no &&
      sudo make install with_llvm=no PG_CONFIG="$PG_CONFIG"
    export PG_DUCKDB_SRC=$PWD
    cd ..
    ```

    The `&&` operators chain the patch, build, and install commands, so if the
    patch fails to apply, pg_duckdb is not built or installed. The build also
    compiles DuckDB's httpfs extension, which pg_duckdb 1.2.3 loads as an
    extension file; step 7 installs it with the others.

    If the compiler rejects `-fexcess-precision=standard` for C++, append the
    line
    `override CXXFLAGS := $(filter-out -fexcess-precision=standard,$(CXXFLAGS))`
    to `pg_duckdb/Makefile.global` and run `make` again.

4. Fetch duckdb-iceberg at the commit that DuckDB 2.0.1 pins, replace its
   DuckDB submodule with DuckDB 2.0.1, and set up vcpkg at the commit that
   DuckDB 2.0.1 builds with:

    ```bash
    git clone --filter=blob:none --no-checkout \
      https://github.com/duckdb/duckdb-iceberg && cd duckdb-iceberg
    git fetch --depth 1 origin f979b5b28a044c49c38a26636ac01bc1f7047fa5
    git checkout f979b5b28a044c49c38a26636ac01bc1f7047fa5
    git submodule update --init --recursive
    rm -rf duckdb
    git clone --depth 1 --branch v2.0.1 --recurse-submodules \
      https://github.com/duckdb/duckdb duckdb
    git clone https://github.com/microsoft/vcpkg ../vcpkg
    git -C ../vcpkg checkout cd61e1e26a038e82d6550a3ebbe0fbbfe7da78e3
    ../vcpkg/bootstrap-vcpkg.sh -disableMetrics
    cp "$COLDFRONT_SRC/docker/iceberg-azure-extension-config-v20.cmake" \
      extension_config.cmake
    ```

5. Apply ColdFront's duckdb-iceberg patches in the following order, and place
   its postgres_scanner patch where the DuckDB build applies it to
   postgres_scanner; [Patching duckdb-iceberg](#patching-duckdb-iceberg) and
   [Patching postgres_scanner](#patching-postgres_scanner) describe each
   patch:

    ```bash
    (
      for p in iceberg-bakery-aware-commit-refresh-v20 \
               iceberg-manifest-list-format-version-v20 \
               iceberg-data-file-format-v20; do
        git apply "$COLDFRONT_SRC/docker/$p.patch" ||
          { echo "failed: $p"; exit 1; }
      done
    )
    mkdir -p duckdb/.github/patches/extensions/postgres_scanner
    cp "$COLDFRONT_SRC/docker/postgres_scanner-bytea-array-v20.patch" \
      duckdb/.github/patches/extensions/postgres_scanner/
    ```

    The parentheses run the loop in a subshell, so a failed patch stops the
    loop with a nonzero status without closing your terminal. If a patch
    fails, fix it before you continue to the next step. The build in the next
    step stops if the postgres_scanner patch does not apply.

6. Build the iceberg, avro, azure, and postgres_scanner extensions with GCC 14,
   because the system compiler, GCC 11, cannot compile the avro extension:

    ```bash
    case "$(uname -m)" in
      x86_64)  VCPKG_TRIPLET=x64-linux ;;
      aarch64) VCPKG_TRIPLET=arm64-linux ;;
    esac
    export VCPKG_ROOT=$PWD/../vcpkg
    export VCPKG_TOOLCHAIN_PATH=$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake
    export VCPKG_TARGET_TRIPLET=$VCPKG_TRIPLET VCPKG_HOST_TRIPLET=$VCPKG_TRIPLET
    export USE_MERGED_VCPKG_MANIFEST=1
    export EXT_CONFIG=$PWD/extension_config.cmake
    export OVERRIDE_GIT_DESCRIBE=v2.0.1
    export CMAKE_BUILD_PARALLEL_LEVEL=$(nproc)
    (
      source /opt/rh/gcc-toolset-14/enable
      make -j"$(nproc)" release
    )
    ```

    The parentheses run the build in a subshell, so GCC 14 applies to this step
    only. `CMAKE_BUILD_PARALLEL_LEVEL` sets the number of parallel compile
    jobs, because the build otherwise compiles on one core.

7. Copy the built extensions, and the httpfs extension from the pg_duckdb
   build, into the pg_duckdb extension directory under the PostgreSQL data
   directory, as
   [`docker/entrypoint.sh`](https://github.com/pgEdge/ColdFront/blob/main/docker/entrypoint.sh)
   does. Set `PGDATA` to your data directory:

    ```bash
    case "$(uname -m)" in
      x86_64)  DUCKDB_PLATFORM=linux_amd64 ;;
      aarch64) DUCKDB_PLATFORM=linux_arm64 ;;
    esac
    EXTDIR="$PGDATA/pg_duckdb/extensions/v2.0.1/$DUCKDB_PLATFORM"
    sudo -u postgres mkdir -p "$EXTDIR"
    for e in iceberg avro azure postgres_scanner; do
      sudo install -o postgres -g postgres -m 644 \
        "build/release/extension/$e/$e.duckdb_extension" "$EXTDIR/"
    done
    HTTPFS=$PG_DUCKDB_SRC/third_party/duckdb/build/release/extension/httpfs
    sudo install -o postgres -g postgres -m 644 \
      "$HTTPFS/httpfs.duckdb_extension" "$EXTDIR/"
    ```

### Building and Configuring the ColdFront Extension

Then, after you prepare pg_duckdb and the DuckDB extensions, use the following
steps to build, install, and configure the `coldfront` extension, which is a
standard PGXS C extension:

1. Build and install the extension:

    ```bash
    cd "$COLDFRONT_SRC/extension/coldfront"
    make                # needs pg_config and the PostgreSQL server dev headers on PATH
    sudo make install PG_CONFIG="$(command -v pg_config)"
    ```

2. Set the following parameters in `postgresql.conf`:

    ```ini
    shared_preload_libraries = 'pg_duckdb,coldfront'
    # The locally built iceberg extension is unsigned.
    duckdb.allow_unsigned_extensions = true
    duckdb.autoinstall_known_extensions = false
    duckdb.postgres_role          = 'coldfront_duckdb'
    coldfront.warehouse           = '<warehouse-name>'
    coldfront.lakekeeper_endpoint = 'http://<lakekeeper-host>:8181/catalog'
    coldfront.local_pg_dsn        = 'host=/var/run/postgresql dbname=<db> user=<role>'
    # Optional, and only with the patched duckdb-iceberg: async cold-write ordering.
    coldfront.iceberg_async_parquet = on
    coldfront.iceberg_bakery_patch  = on
    ```

3. Restart PostgreSQL so that the server loads pg_duckdb and ColdFront:

    ```bash
    sudo systemctl restart postgresql-18
    ```

    !!! hint

        ColdFront loads only through `shared_preload_libraries`. On a server that
        does not preload it, `CREATE EXTENSION coldfront` fails with the error
        `coldfront must be loaded via shared_preload_libraries`; add `coldfront`
        after `pg_duckdb` in that setting and restart the server.

4. Create the `coldfront_duckdb` role that `duckdb.postgres_role` names. Only
   members of that role can use DuckDB; if you leave the parameter out, only
   superusers can use DuckDB, and `coldfront.grant_app_access()` returns an
   error. Create the role before you grant access to an application role:

    ```sql
    CREATE ROLE coldfront_duckdb NOLOGIN;
    ```

See the [Configuring PostgreSQL](configuration.md#configuring-postgresql)
section of the Configuring ColdFront guide for the remaining parameters, and
[Connecting to ColdFront](connecting.md) for granting application roles access
with `coldfront.grant_app_access()`.

## Building ColdFront from Source on Docker

!!! warning

    The Docker image is built for development and testing. Its `pg_hba.conf`
    trusts every connection from any address without a password, so do not
    expose the containers to an untrusted network.

Before you build ColdFront on Docker, make sure that you have the following:

- Docker.
- Network access to GitHub, ghcr.io, quay.io, curl.se, and the distribution's
  RPM repositories.
- A few GB of disk space and RAM, and 30 to 60 minutes for the base compile.
- Go 1.26.11 or later (pinned in
  [go.mod](https://github.com/pgEdge/ColdFront/blob/main/go.mod)) and `make`,
  to build the archiver and the partitioner; `make build` produces
  `./bin/archiver` and `./bin/partitioner`.
- golangci-lint, to build the compactor with `make compactor`.

### Preparing the DuckDB Base Image

When the prerequisites are in place, start with the DuckDB base image, which
holds the components that take longest to compile.
[`docker/Dockerfile.duckdb15-base`](https://github.com/pgEdge/ColdFront/blob/main/docker/Dockerfile.duckdb15-base)
contains the recipe for the base image: it fetches the requirements, applies
the ColdFront patches that [Understanding ColdFront's DuckDB
Stack](#understanding-coldfronts-duckdb-stack) describes, and compiles a set of
components. The following table shows each component and its source:

| Component | Source |
|---|---|
| libcurl 8.12.0 | The recipe builds libcurl from source from `curl.se`, because DuckDB 2.0.1's httpfs extension needs curl 7.77 or later at compile time and the pgEdge base ships 7.76.1. |
| pg_duckdb 1.2.3 (DuckDB 2.0.1) | `github.com/duckdb/pg_duckdb` @ `b4ef0b46`, the `v1.2.3` tag, with ColdFront's `EXTRACT` field-quoting patch applied; its build also produces the httpfs extension |
| duckdb-iceberg | `github.com/duckdb/duckdb-iceberg` @ `f979b5b2`, the commit DuckDB 2.0.1 pins |
| DuckDB 2.0.1 | `github.com/duckdb/duckdb`, tag `v2.0.1`, which replaces duckdb-iceberg's own DuckDB submodule |
| duckdb-avro, duckdb-azure, duckdb-postgres | `github.com/duckdb/duckdb-avro` @ `4176191c`, `github.com/duckdb/duckdb-azure` @ `bf93a0af`, and `github.com/duckdb/duckdb-postgres` @ `8b9d0bbe` with ColdFront's postgres_scanner patch, pinned in `docker/iceberg-azure-extension-config-v20.cmake` |
| vcpkg | `github.com/microsoft/vcpkg` @ `cd61e1e2`, the commit DuckDB 2.0.1 builds with |
| pgvector and the PostgreSQL development headers | The `pgedge-pgvector_<pg>` and `pgedge-postgresql<pg>-devel` packages from the pgEdge package repositories |
| Base images | `ghcr.io/pgedge/pgedge-postgres`, at the immutable `-minimal` tag the recipe names for each PostgreSQL major, and `quay.io/pypa/manylinux_2_28_<arch>` |

The base image is built in three Docker stages:

1. The first stage builds libcurl, patches pg_duckdb, and then builds pg_duckdb
   and the httpfs extension.
2. The second stage clones duckdb-iceberg at the pinned commit, applies
   ColdFront's patches (see [Patching duckdb-iceberg](#patching-duckdb-iceberg)
   and [Patching postgres_scanner](#patching-postgres_scanner)), and compiles
   the iceberg, avro, azure, and postgres_scanner extensions with vcpkg.
3. The third stage assembles the runtime image and installs pgvector and the
   PostgreSQL development headers.

The app image compiles the `coldfront` extension against the headers in the
base image. Every install from the pgEdge package repositories happens in this
recipe, so the app image build needs no repository client certificate.

The build checks that each patch applies cleanly before applying it. If a patch
no longer applies, the build stops with an error instead of producing an image
with an unpatched duckdb-iceberg. An unpatched duckdb-iceberg fails with HTTP
409 errors under concurrent writes and writes manifests that strict Apache
Iceberg readers reject.

!!! note "pg_duckdb pin"

    The base pins pg_duckdb to `b4ef0b46`, the commit of the `v1.2.3` tag,
    whose duckdb submodule is the DuckDB `v2.0.1` tag. A commit is fixed for
    reproducible builds, where a tag can move.

!!! note "Base foundation"

    The base is `FROM ghcr.io/pgedge/pgedge-postgres`, at an immutable
    `-minimal` tag for each PostgreSQL major; you need pull access to that
    image (or substitute an equivalent PostgreSQL base with the same layout).

### Building and Starting the ColdFront Containers

Then, build the base image and start the ColdFront containers. Docker Compose
builds the ColdFront PostgreSQL image and starts it with Lakekeeper, the
database that Lakekeeper stores its catalog in, and, with the `local-store`
profile, a SeaweedFS object store for testing. Together, these containers make
up the ColdFront stack.

The build runs in two stages. Splitting it keeps the slow compiles in a base
image that rarely changes, so rebuilding ColdFront itself takes seconds and
always uses the current source:

1. Clone the ColdFront repository, change to its directory, and set
   `PG_MAJOR` to the PostgreSQL major version to build, 16, 17, 18, or 19:

    ```bash
    git clone https://github.com/pgEdge/ColdFront coldfront && cd coldfront
    export PG_MAJOR=18
    ```

    The later commands in this section and in
    [Verifying the Build](#verifying-the-build) read `PG_MAJOR`, so run them in
    the same shell.

2. Build the base image, which compiles pg_duckdb on DuckDB 2.0.1 and the
   patched duckdb-iceberg that
   [Understanding ColdFront's DuckDB Stack](#understanding-coldfronts-duckdb-stack)
   describes. The build takes 30 to 60 minutes and needs network access and a
   few GB of disk space and RAM. The build installs from the pgEdge package
   repositories, so the command passes your repository client certificate and
   key, `client.crt` and `client.key` at the repo root, as build secrets; the
   build never stores them in the image:

    ```bash
    docker build -f docker/Dockerfile.duckdb15-base \
      --build-arg PG_MAJOR="$PG_MAJOR" \
      --secret id=repo_client_crt,src=client.crt \
      --secret id=repo_client_key,src=client.key \
      -t "ghcr.io/pgedge/coldfront-duckdb-base:pg$PG_MAJOR" .
    ```

    pgEdge also publishes the base image as
    `ghcr.io/pgedge/coldfront-duckdb-base:pg16`, `:pg17`, `:pg18`, and `:pg19`,
    and tags the image each release builds on with the release version, for
    example `ghcr.io/pgedge/coldfront-duckdb-base:pg18-v1.0.0`. If you skip
    this step, the next step uses the published image and needs no repository
    client certificate. To build on another published image, such as the
    release tag of the version you checked out, set `COLDFRONT_BASE` to its
    full name. Docker builds on a published image that is already in your
    local image cache without checking for a newer one, so after you update
    your checkout, pull the image again:

    ```bash
    docker pull "ghcr.io/pgedge/coldfront-duckdb-base:pg$PG_MAJOR"
    ```

3. Build the app image and start the stack. The app image, built from
   [`docker/Dockerfile.duckdb15`](https://github.com/pgEdge/ColdFront/blob/main/docker/Dockerfile.duckdb15),
   starts from your local base image if you built one in step 2, or from the
   published image otherwise, and compiles only the `coldfront` extension.
   The commands publish each port on the loopback address only, because the
   PostgreSQL server trusts every connection and Lakekeeper runs without
   authentication:

    ```bash
    export COLDFRONT_PG_PORT=127.0.0.1:5432 COLDFRONT_LK_PORT=127.0.0.1:8181 \
      COLDFRONT_S3_PORT=127.0.0.1:8333
    docker compose up -d --build
    ```

    Compose builds the app image for the version in `PG_MAJOR`. The exported
    port variables apply to every later Compose command in the same shell,
    including the commands in [Verifying the Build](#verifying-the-build).
    Without them, Compose publishes the ports on every network interface. The
    command starts a single-node stack for one host, and keeps the PostgreSQL
    database in the `pgdata` volume, so a container that Compose recreates
    starts on the existing database. The repository's other Compose files,
    `docker-compose.matrix.yml` and `docker-compose.mesh.yml`, are for CI
    rather than for end-user setups.

### Using Environment Variables

After the stack is running, you can change how the ColdFront container starts
with environment variables. The entrypoint reads the following variables when
the container starts. It writes the server settings they control into
`postgresql.conf` only when the data directory is empty, so a change to one of
them takes effect on a fresh volume or after editing `postgresql.conf` by hand.
The following table describes each variable:

| Variable | Default | Effect |
|----------|---------|--------|
| `PG_MAJOR` | set by the image | The PostgreSQL major version that the entrypoint starts. The image sets this variable from the `PG_MAJOR` build argument, so any value you set when you run the container must match the version the image was built for. |
| `MESH` | `off` | `on` adds `snowflake` and `spock` to `shared_preload_libraries` and writes the mesh settings: logical WAL, Spock DDL replication, `snowflake.node` and `coldfront.loopback_dsn`. |
| `COLDFRONT_WAREHOUSE` | `wh` | The Lakekeeper warehouse name written to `coldfront.warehouse`. |
| `COLDFRONT_LAKEKEEPER` | `http://lakekeeper:8181/catalog` | The catalog endpoint written to `coldfront.lakekeeper_endpoint`. |
| `COLDFRONT_SNOWFLAKE_NODE` | `1` | The `snowflake.node` value of a mesh member; every member needs a distinct one. |
| `COLDFRONT_DUCKDB_ROLE` | `coldfront_duckdb` | The role written to `duckdb.postgres_role` and created `NOLOGIN`; an empty value keeps pg_duckdb's superuser-only default. |
| `COLDFRONT_STANDBY_OF` | unset | The host of a primary. The container then fills an empty data directory with `pg_basebackup` from that host and starts as a streaming standby. |
| `COLDFRONT_DUCKDB_VERSION` | `v2.0.1` | The version directory under `$PGDATA/pg_duckdb/extensions/` that receives the patched DuckDB extensions and httpfs. |
| `COLDFRONT_DUCKDB_PLATFORM` | from `uname -m` | The platform directory under that version, `linux_amd64` or `linux_arm64`. |

### Verifying the Build

After you start the stack, a self-contained smoke test confirms that the stack
works end to end: pg_duckdb, the patched duckdb-iceberg, Lakekeeper, and the
object store. The fastest path needs no cloud credentials, because it uses the
SeaweedFS S3 emulator that the stack includes under the `local-store` profile:

1. In the shell where you exported `PG_MAJOR` and the port variables, bring
   the stack up with the `local-store` profile:

    ```bash
    docker compose --profile local-store up -d --build
    ```

2. Wait until `docker compose ps` reports the Lakekeeper container as healthy:

    ```bash
    until docker compose ps lakekeeper | grep -q '(healthy)'; do sleep 2; done
    ```

3. Bootstrap Lakekeeper, create the `wh` warehouse against the SeaweedFS
   credentials in
   [`docker/seaweedfs-s3.json`](https://github.com/pgEdge/ColdFront/blob/main/docker/seaweedfs-s3.json),
   and seed the `public` namespace:

    ```bash
    curl -sf -X POST http://localhost:8181/management/v1/bootstrap \
      -H 'Content-Type: application/json' -d '{"accept-terms-of-use":true}'

    WID=$(curl -s -X POST http://localhost:8181/management/v1/warehouse \
      -H 'Content-Type: application/json' -d '{
        "warehouse-name":"wh",
        "storage-profile":{"type":"s3","bucket":"iceberg","region":"us-east-1",
          "endpoint":"http://seaweedfs:8333","path-style-access":true,
          "flavor":"s3-compat","sts-enabled":false,"remote-signing-enabled":false},
        "storage-credential":{"type":"s3","credential-type":"access-key",
          "aws-access-key-id":"admin","aws-secret-access-key":"adminsecret"}
      }' \
      | grep -oE '"warehouse-id":"[^"]+"' | cut -d'"' -f4)

    if [ -z "$WID" ]; then
      echo "No warehouse ID - check that the warehouse create succeeded."
    else
      curl -s -X POST "http://localhost:8181/catalog/v1/$WID/namespaces" \
        -H 'Content-Type: application/json' -d '{"namespace":["public"]}'
    fi
    ```

    If you run these commands again after the warehouse exists, the create
    request fails and `WID` is empty. Set `WID` to the `warehouse-id` of the
    `wh` warehouse in the output of `curl -s
    http://localhost:8181/management/v1/warehouse`, then rerun the namespace
    request.

4. Create the extensions, set the cold-store secret, create a decoupled table,
   insert a row, and read it back through Iceberg:

    ```bash
    psql -h localhost -U coldfront -d coldfront <<'SQL'
    CREATE EXTENSION IF NOT EXISTS pg_duckdb;
    CREATE EXTENSION IF NOT EXISTS coldfront;
    SELECT coldfront.set_storage_secret('admin', 'adminsecret', 'seaweedfs:8333');
    SELECT coldfront.create_iceberg_table('public', 'events',
      '[{"name":"id","type":"bigint"},{"name":"ts","type":"timestamptz"},{"name":"note","type":"text"}]'::jsonb,
      '{month(ts)}');
    INSERT INTO events VALUES (1, now(), 'hello');
    SELECT count(*) FROM events;
    SQL
    ```

    The final query returns a count of `1` when the stack works end to end:
    ColdFront wrote the row to the object store through Iceberg and read it
    back.

To set up ColdFront against your own object store, bring the stack up without
the `local-store` profile and complete the following steps:

1. Bootstrap Lakekeeper, which initializes the catalog so that it accepts
   requests, as
   [Bootstrapping Lakekeeper](configure_lakekeeper.md#bootstrapping-lakekeeper)
   describes.
2. Create a Lakekeeper warehouse that points at your bucket, and an Iceberg
   namespace in that warehouse, as the same section describes.
3. Create the `pg_duckdb` and `coldfront` extensions in each database that
   uses ColdFront, as
   [Configuring PostgreSQL for Lakekeeper](configure_lakekeeper.md#configuring-postgresql-for-lakekeeper)
   describes.
4. Store the object store credentials with
   `coldfront.set_storage_secret()`, as the same section describes.
5. Create a table and tier it to the object store, as
   [Using ColdFront in Tiered Mode](usage_tiered.md) describes.

## Upgrading ColdFront

An upgrade replaces the ColdFront binaries, pg_duckdb, and ColdFront's DuckDB
extensions, and then updates the SQL objects of the `pg_duckdb` and
`coldfront` extensions in each database. The rows in PostgreSQL and the
Iceberg tables in the object store stay where they are. In a distributed
deployment, stop writes on every node, upgrade every node, and resume writes
after the last node runs the new release.

An upgrade cannot be undone: pg_duckdb and the `coldfront` extension have no
downgrade scripts, so back up each database before the upgrade if you may
need to return to the earlier release.

### Upgrading a Package Installation

Upgrade the ColdFront packages, the pg_duckdb package, and the DuckDB
extension package in one package manager transaction. The ColdFront extension
package requires the other two packages without a minimum version, so an
upgrade of that package alone keeps the earlier pg_duckdb and DuckDB
extensions, and the new `coldfront` extension does not run on them. The
DuckDB extension package installs the extensions for each DuckDB version
in a directory of their own under `duckdb.extension_directory`, so the
existing configuration loads the new extensions. Restart PostgreSQL, and then
update the extensions as [Updating the Extensions](#updating-the-extensions)
describes.

### Upgrading a Bare-Metal Build

Repeat the steps in
[Building ColdFront from Source on Bare Metal](#building-coldfront-from-source-on-bare-metal)
with the source of the new release, with two changes to the steps in
[Preparing pg_duckdb and the DuckDB Extensions](#preparing-pg_duckdb-and-the-duckdb-extensions).
Run those steps from a new, empty working directory, so that the steps clone
pg_duckdb, duckdb-iceberg, and vcpkg at the versions that the new release
builds with. The ColdFront checkout from the earlier build already exists; in
step 2, use the following commands in place of the `git clone` command to
update the checkout to the new release:

```bash
git -C "$HOME/coldfront" fetch --tags
git -C "$HOME/coldfront" checkout <release-tag>
export COLDFRONT_SRC=$HOME/coldfront
```

Step 7 copies the extensions into the directory for the new DuckDB version.
Restart PostgreSQL, and then update the extensions as
[Updating the Extensions](#updating-the-extensions) describes.

### Upgrading a Docker Installation

A Docker installation upgrades by rebuilding the stack from the new release.
Compose keeps the PostgreSQL database in the `pgdata` volume, so the new
container starts on the existing database. A stack started from the
`docker-compose.yml` of ColdFront 1.0.0 has no such volume and keeps its
database inside the PostgreSQL container, so its first upgrade copies the
database into the volume before Compose replaces the container.

Run the following steps from the checkout directory, in a shell where
`PG_MAJOR` and the `COLDFRONT_PG_PORT`, `COLDFRONT_LK_PORT`, and
`COLDFRONT_S3_PORT` variables are set as they were for the installation, and
give each `docker compose` command the options, such as
`--profile local-store`, that started the stack:

1. Stop the PostgreSQL container, and keep its name for the copy in step 4:

    ```bash
    docker compose stop db
    OLD_DB=$(docker compose ps --all --quiet db)
    ```

2. Update the checkout to the new release, and pull the published base image
   for it, or build the base image again as
   [Building and Starting the ColdFront Containers](#building-and-starting-the-coldfront-containers)
   describes:

    ```bash
    git fetch --tags && git checkout <release-tag>
    docker pull "ghcr.io/pgedge/coldfront-duckdb-base:pg$PG_MAJOR"
    ```

3. Build the app image of the new release:

    ```bash
    docker compose build db
    ```

4. On a stack started from the `docker-compose.yml` of ColdFront 1.0.0, copy
   the database into the `pgdata` volume. The command streams the data
   directory out of the stopped container and unpacks it, with its owner and
   permissions, in a one-off container of the new image that mounts the
   volume. Skip this step on a stack that already has the volume:

    ```bash
    docker cp "$OLD_DB:/var/lib/pgsql/$PG_MAJOR/data" - |
      docker compose run --rm --no-deps -T --user root --entrypoint tar db \
        -x -C "/var/lib/pgsql/$PG_MAJOR"
    ```

5. Start the stack. Compose replaces the PostgreSQL container with one of the
   new image on the `pgdata` volume. At every start, the container copies the
   image's DuckDB extensions into the data directory, under the directory for
   the image's DuckDB version, so the server loads the new builds:

    ```bash
    docker compose up -d
    ```

6. Update the extensions as
   [Updating the Extensions](#updating-the-extensions) describes.

### Updating the Extensions

After PostgreSQL runs the new binaries, update the SQL objects of both
extensions before applications resume writes. Run the following statements
in each database that uses ColdFront, and on every node of a distributed
deployment:

```sql
ALTER EXTENSION pg_duckdb UPDATE;
ALTER EXTENSION coldfront UPDATE;
```

A statement that finds its extension already at the new version changes
nothing.

## Understanding ColdFront's DuckDB Stack

ColdFront runs on a DuckDB 2.0 stack that consists of PostgreSQL, pg_duckdb
1.2.3 built on DuckDB 2.0.1, and patched builds of duckdb-iceberg and
duckdb-postgres. When you install ColdFront from packages, the package manager
installs these patched dependencies for you; when you build ColdFront from
source, you need to build and install the patched dependencies yourself.

The duckdb-iceberg build includes the following ColdFront patches:

- the bakery-aware commit-refresh patch (the no-409 guarantee for
  concurrent cold-tier writers).
- two strict-reader interop patches, so apache/iceberg-go, the cold-tier
  compactor, can read the manifests duckdb-iceberg writes.

ColdFront also patches duckdb-postgres, DuckDB's `postgres` extension, so that
a query DuckDB sends to PostgreSQL returns a `bytea[]` column with its type,
and pg_duckdb, to close a security vulnerability.
[Patching postgres_scanner](#patching-postgres_scanner) and
[Patching pg_duckdb](#patching-pg_duckdb) explain each patch.

The stack is built from the pinned upstream commits plus ColdFront's patches,
all from sources you can fetch.

### Patching duckdb-iceberg

ColdFront applies the following patches to duckdb-iceberg:

| Patch | What it does |
|---|---|
| `iceberg-bakery-aware-commit-refresh-v20` | Reloads each table a transaction appends to from the catalog, with its manifest list, before the first commit attempt rather than after a conflict, so concurrent cold writers that the bakery serializes never get a Lakekeeper 409 (the no-409 guarantee). |
| `iceberg-manifest-list-format-version-v20` | Adds the spec-optional `format-version` key to the manifest-list metadata so strict Apache readers parse the entries as v2. |
| `iceberg-data-file-format-v20` | Upper-cases the data-file format in the manifest to match the spec enum strict readers check case-sensitively. |

The following list explains what each patch contributes:

- The bakery patch (`iceberg-bakery-aware-commit-refresh-v20`) is required for
  the no-409 guarantee.
- The two interop patches (`iceberg-manifest-list-format-version-v20` and
  `iceberg-data-file-format-v20`) make the manifests that duckdb-iceberg writes
  readable by strict Apache Iceberg readers, such as the cold-tier compactor,
  which uses apache/iceberg-go. They have no effect on pg_duckdb's own reads.

[`docker/Dockerfile.duckdb15-base`](https://github.com/pgEdge/ColdFront/blob/main/docker/Dockerfile.duckdb15-base)
is the definitive source for every pinned source and compile step.

### Patching postgres_scanner

ColdFront applies one patch to duckdb-postgres, which DuckDB builds as the
`postgres_scanner` extension: `postgres_scanner-bytea-array-v20`.

DuckDB sends a query that reads a PostgreSQL table to PostgreSQL as SQL when
it can, and reads the result through the column types that PostgreSQL reports.
duckdb-postgres names every built-in array type that ColdFront stores except
`bytea[]`, which then reads as text, so a cold write whose source reads a
`bytea[]` column fails. The patch maps `bytea[]` to a list of `BLOB` values,
as the extension already does when it scans the table.

### Patching pg_duckdb

ColdFront applies one patch to pg_duckdb, `pg_duckdb-extract-field-quoting`,
which closes a security vulnerability.

pg_duckdb converts each query it runs on DuckDB into SQL text, using its own
copies of PostgreSQL's `ruleutils.c`. Those copies write the field name in
`EXTRACT(field FROM x)` exactly as given, without quotes. PostgreSQL's parser
accepts any string as the field name, so a crafted field name could reach
DuckDB as SQL and run there with the session's attachments and secrets.

The patch quotes the field name, as PostgreSQL's own `ruleutils.c` has done
since its fix for CVE-2026-15741. A valid field name, such as `year`, is
unchanged. Any other string is quoted, so DuckDB rejects it as a field name and
pg_duckdb hands the query back to PostgreSQL, which then rejects the unit. The
pg_duckdb packages built from `packaging/pg_duckdb` include the same patch.

## Next Steps

To go further with ColdFront, consult the following guides:

- The [Configuring ColdFront](configuration.md) guide details PostgreSQL
  and ColdFront's own configuration.
- The [Configuring Lakekeeper](configure_lakekeeper.md) guide installs,
  configures, and bootstraps Lakekeeper, then installs the extensions that
  each database needs.
- The [Using ColdFront](using_coldfront/index.md) guide documents the tiered,
  decoupled, and standalone partitioned modes.
- The [Configuring your Object Store](object_store.md) guide connects the
  cold tier to an S3-compatible store, AWS S3, Google Cloud Storage, or Azure
  ADLS Gen2.
- The [Testing and Continuous Integration](testing_ci.md) guide describes how
  to run ColdFront's test suite and how CI tests each change.
