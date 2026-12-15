#!/usr/bin/env bash
# apply-base-patches.sh <family> <dir>: take every docker/<family>-*.patch that
# docker/Dockerfile.duckdb15-base copies in, in the recipe's order, so a package
# is built from the same patch list as the base image. The postgres_scanner
# patches are copied into <dir>, the .github/patches/extensions/postgres_scanner
# directory of the DuckDB checkout, whose build fetches postgres_scanner and
# applies them (APPLY_PATCHES). Any other family's are applied to the git
# checkout <dir>; git apply --check fails loudly on patch rot.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
patches="$(sed -n "s#^COPY \(docker/$1-[^[:space:]]*\.patch\).*#\1#p" "$root/docker/Dockerfile.duckdb15-base")"
[ -n "$patches" ] || { echo "no docker/$1-*.patch in the base recipe" >&2; exit 1; }
for p in $patches; do
    if [ "$1" = postgres_scanner ]; then
        mkdir -p "$2"
        cp "$root/$p" "$2/"
    else
        git -C "$2" apply --check "$root/$p"
        git -C "$2" apply         "$root/$p"
    fi
done
