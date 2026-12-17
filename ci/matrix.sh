#!/bin/bash
# ci/matrix.sh — the ColdFront CI gate.
#
# Runs the host-side preflight ONCE (gofmt, go vet, golangci-lint, shellcheck,
# hadolint, actionlint, unit tests, build, docs, base recipe hash, released
# extension scripts),
# then exercises the canonical user journey (ci/journey.sh) across deployment
# cells. The journey is the single spec; a "cell" is one
# PG-major × topology × mode × target combination. Per-cell the topology script
# brings the stack up, runs the pg_regress unit layer + the journey, and tears
# down.
#
# Usage:
#   ci/matrix.sh --quick   one verified cell (PG18 · vanilla · tiered · primary)
#                          plus the pg_regress unit layer — the fast pre-commit
#                          gate. run-ci-local.sh is a thin wrapper over this.
#   ci/matrix.sh --full    the whole matrix. Cells without a verified topology
#                          yet are listed as PENDING with the reason — never
#                          skipped silently — so coverage is always explicit.
#
# Matrix dimensions:
#   PG major : 16 · 17 · 18
#   topology : vanilla (single node) · mesh (3-node Spock)
#   mode     : tiered (hot PG + cold Iceberg) · decoupled (all-Iceberg)
#   target   : primary (read+write) · standby (read-only physical replica)
# Failover is delegated to Patroni and is out of scope (see ci/runbooks/).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=ci/lib.sh
source "$SCRIPT_DIR/lib.sh"
cd "$ROOT" || exit 1

SCOPE=""; BE_ONLY=""
while [ $# -gt 0 ]; do case "$1" in
  --quick) SCOPE="quick"; shift;;
  --full)  SCOPE="full";  shift;;
  --backend) SCOPE="backend"; BE_ONLY="$2"; shift 2;;   # one backend's vanilla cells, no preflight (a cloud job)
  *) echo "matrix.sh: unknown arg $1"; exit 2;;
esac; done
[ -n "$SCOPE" ] || { echo "usage: ci/matrix.sh --quick|--full|--backend <backend>"; exit 2; }

# ── Preflight (host-side, once) ──────────────────────────────────────────────
# lint <docker run args...>: run a pinned linter image over the tree, read-only,
# so the local gate and GitHub run the same linter versions.
lint() { docker run --rm -v "$ROOT:/mnt:ro" -w /mnt "$@"; }

preflight() {
    step "preflight 1: gofmt"
    if [ -n "$(gofmt -l .)" ]; then gofmt -d .; fail "code is not formatted"; exit 1; fi
    pass "formatting ok"

    step "preflight 2: go vet"
    if ! go vet ./...; then fail "go vet found issues"; exit 1; fi
    pass "vet clean"

    step "preflight 3: golangci-lint"
    local linter="${GOLANGCI_LINT:-$(command -v golangci-lint || echo "$HOME/go/bin/golangci-lint")}"
    if [ ! -x "$linter" ]; then
        fail "golangci-lint not found (go install github.com/golangci/golangci-lint/cmd/golangci-lint@latest or set GOLANGCI_LINT)"
        exit 1
    fi
    if ! "$linter" run ./...; then fail "golangci-lint found issues"; exit 1; fi
    pass "lint clean"

    step "preflight 4: shellcheck"
    local scripts
    mapfile -t scripts < <({ git ls-files '*.sh'; git grep -InE '^#!.*[/ ](ba|da)?sh( |$)' | awk -F: '$2 == 1 {print $1}'; } | sort -u)
    if ! lint koalaman/shellcheck:v0.11.0 -x --source-path=SCRIPTDIR -S warning "${scripts[@]}"; then
        fail "shellcheck found issues"; exit 1
    fi
    pass "shellcheck clean (${#scripts[@]} scripts)"

    step "preflight 5: hadolint"
    local dockerfiles
    mapfile -t dockerfiles < <(git ls-files '*Dockerfile*')
    if ! lint hadolint/hadolint:v2.15.1 hadolint "${dockerfiles[@]}"; then fail "hadolint found issues"; exit 1; fi
    pass "hadolint clean (${#dockerfiles[@]} Dockerfiles)"

    step "preflight 6: actionlint"
    # -u 0: the image's default user (guest) cannot read an owner-only checkout.
    if ! lint -u 0 -e SHELLCHECK_OPTS='-S warning' rhysd/actionlint:1.7.12; then fail "actionlint found issues"; exit 1; fi
    pass "actionlint clean"

    step "preflight 7: unit tests"
    if ! make test 2>&1; then fail "unit tests"; exit 1; fi
    pass "unit tests"

    step "preflight 8: build"
    if ! make build 2>&1; then fail "build"; exit 1; fi
    pass "build ($(ls -lh bin/archiver 2>/dev/null | awk '{print $5}'))"
    if ! bin/archiver --version | grep -q . || ! bin/partitioner --version | grep -q .; then
        fail "--version"; exit 1
    fi
    pass "--version ($(bin/archiver --version))"

    step "preflight 9: compactor module (separate go.mod — iceberg-go)"
    if ! make compactor GOLANGCI="$linter" 2>&1; then fail "compactor module"; exit 1; fi
    pass "compactor (vet, lint, test, build $(ls -lh bin/compactor 2>/dev/null | awk '{print $5}'))"
    if ! bin/compactor --version | grep -q .; then fail "compactor --version"; exit 1; fi

    step "preflight 10: docs (mkdocs build --strict)"
    if ! command -v mkdocs >/dev/null 2>&1; then
        fail "mkdocs not found (pip install mkdocs-material)"; exit 1
    fi
    if ! mkdocs build --strict 2>&1; then fail "mkdocs build --strict"; exit 1; fi
    pass "docs build --strict"

    step "preflight 11: base recipe hash (ci/base-ref.sh)"
    local tag tmp patch
    tag="$(ci/base-ref.sh)"
    patch="$(sed -n 's/^COPY \(docker\/[^[:space:]]*\.patch\).*/\1/p' docker/Dockerfile.duckdb15-base | head -1)"
    tmp="$(mktemp -d)"; mkdir -p "$tmp/ci"; cp ci/base-ref.sh "$tmp/ci/"; cp -r docker "$tmp/"
    [ -n "$patch" ] && echo >> "$tmp/$patch"
    if [[ "$tag" =~ ^r[0-9a-f]{8}$ ]] && [ "$("$tmp/ci/base-ref.sh")" != "$tag" ]; then
        pass "base recipe hash $tag, and a patch edit changes it"
    else
        fail "ci/base-ref.sh: got '$tag'"; rm -rf "$tmp"; exit 1
    fi
    rm -rf "$tmp"

    # A database on a release runs that release's extension scripts, and
    # reaches a later version only through upgrade scripts, so a script a
    # release shipped never changes: a later change goes in a new upgrade script.
    step "preflight 12: extension scripts the latest release shipped"
    local rel f changed=""
    if ! rel="$(latest_release)"; then fail "no vX.Y.Z release tag, locally or on origin"; exit 1; fi
    for f in $(git ls-tree --name-only "$rel" extension/coldfront/ | grep '/coldfront--.*\.sql$' || true); do
        git diff --quiet "$rel" -- "$f" || changed="$changed $f"
    done
    if [ -n "$changed" ]; then
        fail "changed since $rel shipped them:$changed (put the change in a new upgrade script)"; exit 1
    fi
    pass "the extension scripts $rel shipped are unchanged"
}

# ── Cells ────────────────────────────────────────────────────────────────────
CELL_FAIL=0
# run_cell <name> <command...>  — run one cell; aggregate its exit code.
run_cell() {
    local name="$1"; shift
    step "CELL ▶ $name"
    if "$@"; then pass "cell: $name"; else fail "cell: $name"; CELL_FAIL=$((CELL_FAIL + 1)); fi
}

# Cells, parameterized by PG major ($1). The topology script owns bring-up, the
# journey, and teardown; --regress runs the pg_regress unit layer (extension
# SQL/hook tests, mode-independent) once per PG major, on the vanilla·tiered
# cell. The journey + assertions are identical across PG majors. Mesh cells run
# a 3-node Spock stack (MESH=on, same image) and add the mesh-only stories
# (cross-node visibility / R-A bakery). Standby cells base-back a read-only
# physical replica and exercise cross-tier reads + clean read-only write
# rejection (gated by ci/probe-standby.sh).
# compose_for <topology> <backend>  — the compose file for a (topology, backend)
# pair. azure has its own composes (the prebuilt coldfront-duckdb15:pg<major>
# image + ADLS storage profile); s3 and gcs share the regular composes, which now
# build docker/Dockerfile.duckdb15 inline — gcs is just the s3 path aimed at
# storage.googleapis.com (HMAC), no image difference. Every cell is DuckDB 2.0.1.
compose_for() {
    case "$1/$2" in
        vanilla/azure) echo docker-compose.matrix-azure.yml;;
        vanilla/azure-vended) echo docker-compose.matrix-azure.yml;;
        mesh/azure)    echo docker-compose.mesh-azure.yml;;
        vanilla/*)     echo docker-compose.matrix.yml;;
        mesh/*)        echo docker-compose.mesh.yml;;
    esac
}

# prebuild_duckdb15 <pg>  — the azure composes reference a prebuilt image
# (coldfront-duckdb15:pg<major>), not an inline build, so build it once per PG
# major before any azure cell. Layers are shared with the regular composes' inline
# duckdb15 build, so after the first this just retags. s3/gcs need no prebuild.
prebuild_duckdb15() {
    local pg="$1"
    step "prebuild coldfront-duckdb15:pg${pg} (azure image)"
    require_base "$pg" || { fail "prebuild coldfront-duckdb15:pg${pg}"; return 1; }
    if docker build -f docker/Dockerfile.duckdb15 --build-arg PG_MAJOR="$pg" \
           --build-arg COLDFRONT_BASE="$COLDFRONT_BASE" \
           -t "coldfront-duckdb15:pg${pg}" . >/dev/null 2>&1; then
        pass "image coldfront-duckdb15:pg${pg}"
    else
        fail "prebuild coldfront-duckdb15:pg${pg}"; return 1
    fi
}

# vcell <pg> <mode> <backend> <target> [regress]  — one vanilla (single-node) cell.
# --regress runs the pg_regress unit layer on the same bring-up (used once per PG
# major on s3·vanilla·tiered·primary). --standby base-backs a read-only replica.
vcell() {
    local pg="$1" mode="$2" be="$3" tgt="$4" reg="${5:-}"
    local cf; cf="$(compose_for vanilla "$be")"
    local a=(--pg "$pg" --mode "$mode" --backend "$be" --compose "$cf")
    [ "$tgt" = standby ] && a+=(--standby)
    [ "$reg" = regress ] && a+=(--regress)
    "$SCRIPT_DIR/topo/vanilla.sh" "${a[@]}"
}

# mcell <pg> <mode> <backend> <target>  — one mesh (3-node Spock) cell. Adds the
# mesh-only stories (cross-node visibility, R-A bakery). --standby base-backs a
# read-only physical replica of db1.
mcell() {
    local pg="$1" mode="$2" be="$3" tgt="$4"
    local cf; cf="$(compose_for mesh "$be")"
    local a=(--pg "$pg" --mode "$mode" --backend "$be" --compose "$cf")
    [ "$tgt" = standby ] && a+=(--standby)
    "$SCRIPT_DIR/topo/mesh.sh" "${a[@]}"
}

# backend_ready <backend>  — THE gating policy (identical here and in GitHub CI):
# s3 is hermetic (SeaweedFS in-compose), so it ALWAYS runs — that is the default
# coverage when no cloud creds are present. The real cloud stores — real AWS S3
# (aws), Azure ADLS (azure), and GCS (gcs) — run ONLY when their credential env
# vars are present; absent, they are reported PENDING and never run (no real
# cloud calls without explicit creds).
backend_ready() {
    case "$1" in
        s3)     return 0;;
        vended) return 0;;   # hermetic: SeaweedFS STS in-compose, no cloud creds
        aws)    [ -n "${COLDFRONT_AWS_ACCESS_KEY:-}" ];;
        # real AWS S3 with vended credentials: the cloud-aws environment's
        # identifiers (no key anywhere); Lakekeeper's identity is the job's OIDC
        # token or, locally, the caller's session
        aws-vended) [ -n "${COLDFRONT_AWS_DATA_ROLE_ARN:-}" ] && [ -n "${COLDFRONT_AWS_EXTERNAL_ID:-}" ] && [ -n "${COLDFRONT_AWS_BUCKET:-}" ];;
        azure)  [ -n "${COLDFRONT_AZURE_CONNECTION_STRING:-}" ];;
        # with the account's key, or with the managed identity and a token (the
        # cloud-azure environment, whose account has key access off)
        azure-vended) [ -n "${COLDFRONT_AZURE_ACCOUNT:-}" ] && { [ -n "${COLDFRONT_AZURE_KEY:-}" ] || [ -n "${COLDFRONT_AZURE_TOKEN_FILE:-}" ]; };;
        gcs)    [ -n "${COLDFRONT_GCS_ACCESS_KEY:-}" ];;
        *)      return 1;;
    esac
}

# coverage_table  — print every matrix cell with RUN / PENDING(reason). No cell is
# ever silently omitted; PENDING states what creds would flip it to RUN. The full
# grid is PG{16,17,18,19} × {vanilla,mesh} × {tiered,decoupled} × {primary,standby} ×
# {s3,aws,azure,gcs} = 128 cells, every one on the DuckDB 2.0.1 patched-iceberg
# image, plus the three vended lanes (S3 STS, Azure SAS and AWS STS credential
# vending) vanilla-only: +48 cells.
coverage_table() {
    step "MATRIX COVERAGE (full grid = 128 cells, all on DuckDB 2.0.1)"
    local pg topo mode tgt be st cell_st
    for pg in 18 19 17 16; do
      for be in s3 aws azure gcs vended azure-vended aws-vended; do
        if backend_ready "$be"; then st="RUN"; else
          case "$be" in
            aws)   st="PENDING (needs COLDFRONT_AWS_* creds)";;
            aws-vended) st="PENDING (needs the cloud-aws environment's COLDFRONT_AWS_* identifiers)";;
            azure) st="PENDING (needs COLDFRONT_AZURE_* creds)";;
            azure-vended) st="PENDING (needs COLDFRONT_AZURE_* creds)";;
            gcs)   st="PENDING (needs COLDFRONT_GCS_* creds)";;
            *)     st="PENDING";;
          esac
        fi
        for topo in vanilla mesh; do
          for mode in tiered decoupled; do
            for tgt in primary standby; do
              cell_st="$st"
              # the vended lanes are vanilla-only; their mesh cells are deferred (row/flag replicates by value).
              { [ "$be" = vended ] || [ "$be" = azure-vended ] || [ "$be" = aws-vended ]; } && [ "$topo" = mesh ] && cell_st="DEFERRED (vanilla-only)"
              printf '    pg%-2s · %-7s · %-9s · %-7s · %-6s : %s\n' "$pg" "$topo" "$mode" "$tgt" "$be" "$cell_st"
            done
          done
        done
      done
    done
}

# ── Drive ─────────────────────────────────────────────────────────────────────
# A cloud job runs one backend's cells and skips the host-side checks, which the
# quick job runs for the same commit, so no linter or docs tool runs next to a
# cloud identity.
[ "$SCOPE" = backend ] || preflight

case "$SCOPE" in
  quick)
    run_cell "pg18·vanilla·tiered·primary·s3" vcell 18 tiered s3 primary regress
    ;;
  backend)
    backend_ready "$BE_ONLY" || { echo "matrix.sh: backend $BE_ONLY has no identifiers in the environment"; exit 2; }
    for pg in ${PG_ONLY:-18}; do
      case "$BE_ONLY" in azure|azure-vended) prebuild_duckdb15 "$pg" || { CELL_FAIL=$((CELL_FAIL + 1)); continue; };; esac
      for mode in tiered decoupled; do
        for tgt in primary standby; do
          run_cell "pg${pg}·vanilla·${mode}·${tgt}·${BE_ONLY}" vcell "$pg" "$mode" "$BE_ONLY" "$tgt"
        done
      done
    done
    ;;
  full)
    # The whole grid: PG{16,17,18,19} × {vanilla,mesh} × {tiered,decoupled} ×
    # {primary,standby} × {s3,aws,azure,gcs} = 128 cells, every one on the DuckDB
    # 2.0.1 patched-iceberg image. PG18 → 19 → 17 → 16 (reference major first); the
    # journey is version-agnostic and the persistent-secret attach path is identical.
    # s3 (SeaweedFS) is hermetic and ALWAYS runs — the default coverage. The real
    # cloud stores aws/azure/gcs are creds-gated: absent their COLDFRONT_* creds
    # they report PENDING and never run (never silently skipped). pg_regress (the
    # unit layer) runs once per major on s3·vanilla·tiered·primary.
    # PG_ONLY restricts the drive loop to a subset of majors (e.g. PG_ONLY="18")
    # so GitHub CI can fan the majors across parallel runners; default = all four.
    for pg in ${PG_ONLY:-18 19 17 16}; do
      # azure cells consume a prebuilt image; build it once per major (cheap after
      # the regular composes' inline build — shared layers). aws/gcs reuse the
      # inline-build composes (real cloud store, no local container), like s3.
      { backend_ready azure || backend_ready azure-vended; } && { prebuild_duckdb15 "$pg" || CELL_FAIL=$((CELL_FAIL + 1)); }
      # vended = SeaweedFS STS credential vending (hermetic, S3 STS); azure-vended =
      # Azure SAS vending (creds-gated). Both vanilla only: their mesh cells are
      # deferred: the storage_secret row (incl. its vended flag) replicates by
      # value, so the static mesh cells already cover that path.
      for be in s3 aws azure gcs vended azure-vended aws-vended; do
        if ! backend_ready "$be"; then
          step "BACKEND $be (pg${pg}) — PENDING (creds absent; set its COLDFRONT_* env to RUN)"
          continue
        fi
        for mode in tiered decoupled; do
          for tgt in primary standby; do
            reg=""
            [ "$be" = s3 ] && [ "$mode" = tiered ] && [ "$tgt" = primary ] && reg=regress
            run_cell "pg${pg}·vanilla·${mode}·${tgt}·${be}" vcell "$pg" "$mode" "$be" "$tgt" "$reg"
            if [ "$be" = vended ] || [ "$be" = azure-vended ] || [ "$be" = aws-vended ]; then
              [ "$mode" = tiered ] && [ "$tgt" = primary ] && \
                step "pg${pg}·mesh·*·*·${be} DEFERRED (vanilla-only; static mesh cells cover storage_secret row/flag replication)"
            else
              run_cell "pg${pg}·mesh·${mode}·${tgt}·${be}"     mcell "$pg" "$mode" "$be" "$tgt"
            fi
          done
        done
      done
    done
    # Operational-hardening checks (ci/ops.sh) — run ONCE on a representative
    # pg18·vanilla·tiered·s3 cell, not per matrix cell. Gated to the pg18 slice so a
    # per-major fan-out (PG_ONLY) still runs it exactly once. Covers graceful
    # degradation under a Lakekeeper or S3 outage (node + hot tier survive; cold
    # I/O fails cleanly and recovers).
    case " ${PG_ONLY:-18 17 16} " in
      *" 18 "*)
        run_cell "ops-hardening (lakekeeper-down, s3-down)" bash "$SCRIPT_DIR/ops.sh" --pg 18
        # Reproducible cross-check of the snowflake id↔epoch math (idmap.go) vs the
        # live extension — once on pg18 (snowflake is version-agnostic).
        run_cell "probe-snowflake (id↔epoch cross-check)" bash "$SCRIPT_DIR/probe-snowflake.sh" --pg 18
        # The documented Docker upgrade from the latest release to this checkout.
        run_cell "upgrade (latest release → this checkout, Docker)" bash "$SCRIPT_DIR/upgrade.sh" --pg 18
        ;;
    esac
    coverage_table
    echo -e "\n  NOTE: s3 and vended (both SeaweedFS-backed) are hermetic and always RUN; vended (S3 STS credential vending) is vanilla-only, its mesh cells deferred. The real cloud stores aws/azure/gcs (and azure-vended, Azure SAS vending, and aws-vended, AWS STS vending) RUN only when their COLDFRONT_* creds are present, else PENDING (tracked, never skipped silently)."
    ;;
esac

echo -e "\n${YELLOW}========================================${NC}"
echo -e "  Preflight + cell-level — Passed: ${GREEN}${PASS}${NC}  Failed: ${RED}${FAIL}${NC}"
echo -e "${YELLOW}========================================${NC}"
[ "$FAIL" -eq 0 ] && [ "$CELL_FAIL" -eq 0 ]
