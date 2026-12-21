#!/usr/bin/env bash
# common.sh - Common environment variables for the ColdFront pg_duckdb package.
#
# NOTE (disk): this package compiles all of DuckDB + extensions with LTO and is
# the heaviest build here — it can exhaust a hosted runner's disk. The release
# workflow frees ~25-30GB before pg_duckdb cells; if that ever still hits "No
# space left on device", the next lever is to move Docker's storage to the
# runner's /mnt (~70GB) disk. See the "Free up disk space" step in
# .github/workflows/release.yml for the ready-to-use snippet.

# Build once per PostgreSQL major version (fan-out across the matrix).
# shellcheck disable=SC2034  # read by pgedge-detect-build-matrix
PER_PG_VERSION=true

# Default PostgreSQL version and derived values
export PG_VERSION="${PG_VERSION:-17.7}"
export PG_MAJOR_VERSION="${PG_VERSION%%.*}"

# pg_duckdb pinned to the v1.2.3 release commit, whose duckdb submodule is the
# v2.0.1 tag. This is an UPSTREAM pin, independent of the ColdFront release tag —
# do NOT derive it from COMPONENT_BRANCH (the builder-action always sets that to
# the ColdFront tag, which is not a pg_duckdb ref). Override only via
# PG_DUCKDB_COMMIT.
export PG_DUCKDB_REPO="https://github.com/duckdb/pg_duckdb"
export PG_DUCKDB_COMMIT="${PG_DUCKDB_COMMIT:-b4ef0b46f024fddbf537d744bff7ebc73a497047}"
export PG_DUCKDB_VERSION="${COMPONENT_VERSION:-1.2.3}"
export PG_DUCKDB_BUILDNUM="${COMPONENT_BUILDNUM:-1}"
# The package epoch. ColdFront v1.0.0 and earlier shipped this package as
# 1.5.4, the DuckDB version, so pg_duckdb's own version needs epoch 1 to sort
# above those packages on upgrade. An epoch never goes down.
export PG_DUCKDB_EPOCH=1

# libcurl built from source and BUNDLED in the package. DuckDB's httpfs links
# CURLSSLOPT_AUTO_CLIENT_CERT (curl >= 7.77); el9 ships 7.76 and debian bullseye
# 7.74, so the system curl can't resolve pg_duckdb.so's symbols at load. 8.12.0
# also fixes CVE-2025-0665. Installed into the PG libdir with a $ORIGIN RUNPATH
# on pg_duckdb.so so it finds the co-located copy without touching the OS libcurl.
export CURL_VERSION="${CURL_VERSION:-8.12.0}"

# DEB only: move a pre-release pretag (e.g. BUILDNUM='rc1_1') into the upstream
# VERSION with a leading '~' (1.5.4~rc1, BUILDNUM=1) so '~' sorts pre-releases
# BELOW stable in dpkg/reprepro. Gated on apt-get so RPM keeps the pretag in
# Release (rpmvercmp already sorts rc1_1 below 1). The source pin is the commit,
# not the version, so this never affects what is built.
if command -v apt-get &>/dev/null; then
    if [[ "$PG_DUCKDB_BUILDNUM" == *_* ]]; then
        PG_DUCKDB_PRETAG="${PG_DUCKDB_BUILDNUM%%_*}"
        export PG_DUCKDB_VERSION="${PG_DUCKDB_VERSION}~${PG_DUCKDB_PRETAG}"
        PG_DUCKDB_BUILDNUM="${PG_DUCKDB_BUILDNUM#*_}"
    fi
fi

export REPO_TYPE="${REPO_TYPE:-daily}"
