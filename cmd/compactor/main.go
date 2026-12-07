// Command compactor consolidates an Iceberg table's many small Parquet data
// files into fewer large ones (data-file compaction) for ColdFront cold tiers,
// through apache/iceberg-go's scans, writer and rewrite commit.
//
// It is a SEPARATE Go module from the archiver on purpose: iceberg-go pulls a
// heavy dependency tree (arrow + cloud SDKs) that must never link into the lean
// ~9 MB archiver binary. The compactor reaches every ColdFront backend through
// iceberg-go's gocloud fileio — S3-compatible (SeaweedFS/MinIO), AWS S3, GCS via
// its S3-interop endpoint, and Azure ADLS Gen2 — and serializes every commit
// through the coldfront bakery so it can never 409 against concurrent cold
// writers (formally cleared in docs/formal: a stock-ordering claimant).
package main

import (
	"context"
	"flag"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"time"

	"github.com/jackc/pgx/v5"

	// Register every fileio backend a ColdFront cold tier can live on:
	//   s3 / s3a / s3n / oss        -> S3-compatible, AWS S3, GCS via S3-interop
	//   abfs / abfss / wasb / wasbs -> Azure ADLS Gen2
	"github.com/apache/iceberg-go/catalog/rest"
	_ "github.com/apache/iceberg-go/io/gocloud"
)

// runOpts is the parsed CLI: compaction always runs (a no-op when there is nothing
// to rewrite); --expire-snapshots and --orphans add opt-in reclaim steps.
type runOpts struct {
	targetSize int64
	dryRun     bool
	expire     bool
	retainLast int
	olderThan  time.Duration
	keepFiles  bool
	orphans    bool
	orphanAge  time.Duration
}

func main() {
	dsn := flag.String("dsn", "", "PostgreSQL connection string (default: the libpq environment); the catalog and the cold-store credential are read from that server")
	tableName := flag.String("table", "", "[schema.]table to maintain; schema (default public) maps to the Iceberg namespace (required)")
	targetMB := flag.Int64("target-size-mb", 0, "compaction: target output Parquet file size in MiB (default: the table's write.target-file-size-bytes, or 512)")
	dryRun := flag.Bool("dry-run", false, "plan only — report what would change, change nothing")
	expire := flag.Bool("expire-snapshots", false, "also expire old snapshots and reclaim the files they alone pinned")
	retainLast := flag.Int("expire-retain-last", 1, "with --expire-snapshots: keep at least this many most-recent snapshots (a floor, not a target)")
	olderThan := flag.Duration("expire-older-than", 168*time.Hour, "with --expire-snapshots: expire snapshots older than this, keeping --expire-retain-last (default 7d; lower it to reclaim compaction bloat sooner)")
	keepFiles := flag.Bool("expire-keep-files", false, "with --expire-snapshots: expire metadata only, leave freed files for an --orphans pass (iceberg-go WithPostCommit(false))")
	orphans := flag.Bool("orphans", false, "also delete orphan files (under the table location, referenced by no retained snapshot)")
	orphanAge := flag.Duration("orphan-age", 72*time.Hour, "with --orphans: only delete files older than this (in-flight-write safety; must be positive)")
	showVersion := flag.Bool("version", false, "print the version and exit")
	flag.Parse()

	if *showVersion {
		fmt.Printf("%s %s (built %s)\n", filepath.Base(os.Args[0]), Version, BuildTime)
		return
	}

	if *tableName == "" {
		fmt.Fprintln(os.Stderr, "usage: compactor --table <name> [--dsn <dsn>] [--target-size-mb N] [--dry-run]"+
			" [--expire-snapshots [--expire-older-than D] [--expire-retain-last N] [--expire-keep-files]]"+
			" [--orphans [--orphan-age D]]")
		os.Exit(2)
	}
	given := false
	flag.Visit(func(f *flag.Flag) { given = given || f.Name == "target-size-mb" })
	if err := checkFlags(*targetMB, given, *orphanAge); err != nil {
		fmt.Fprintf(os.Stderr, "compactor: %v\n", err)
		os.Exit(2)
	}
	o := runOpts{
		targetSize: *targetMB << 20,
		dryRun:     *dryRun,
		expire:     *expire,
		retainLast: *retainLast,
		olderThan:  *olderThan,
		keepFiles:  *keepFiles,
		orphans:    *orphans,
		orphanAge:  *orphanAge,
	}
	if err := run(*dsn, *tableName, o); err != nil {
		fmt.Fprintf(os.Stderr, "compactor: %v\n", err)
		os.Exit(1)
	}
}

// checkFlags refuses, before anything connects, a --target-size-mb given below 1
// or one whose byte count overflows int64, and an --orphan-age of 0 or less,
// which lets an orphan pass delete files a writer has staged but not yet
// committed.
func checkFlags(targetMB int64, given bool, orphanAge time.Duration) error {
	const maxMB = math.MaxInt64 >> 20
	if given && (targetMB < 1 || targetMB > maxMB) {
		return fmt.Errorf("--target-size-mb must be between 1 and %d, got %d", maxMB, targetMB)
	}
	if orphanAge <= 0 {
		return fmt.Errorf("--orphan-age must be positive, got %s", orphanAge)
	}
	return nil
}

// run executes the requested maintenance for one table: compaction (always; a no-op
// when there is nothing to rewrite), then optional snapshot expiry and orphan-file deletion.
// Each mutating step runs under the bakery claim; a pure --dry-run mutates nothing and
// takes no claim.
func run(dsn, tableName string, o runOpts) error {
	ctx := context.Background()
	cfg, err := loadServerConfig(ctx, dsn)
	if err != nil {
		return err
	}

	cat, err := openCatalog(ctx, cfg)
	if err != nil {
		return fmt.Errorf("connect lakekeeper: %w", err)
	}

	// The bakery claim key MUST be byte-identical to the cold-write path's so every
	// mutating step mutually-excludes with concurrent cold writers. Cold writes claim
	// the stored tiered_views.iceberg_table, which every registration spells this
	// way, each part quoted: the archiver with pgx.Identifier.Sanitize
	// (cmd/archiver/main.go icebergRef), create_iceberg_table() and adoption with
	// coldfront._iceberg_ref.
	schema, table := splitSchemaTable(tableName)
	icebergRef := pgx.Identifier{"ice", schema, table}.Sanitize()

	claim, closeConn := newClaimer(ctx, dsn, icebergRef)
	defer closeConn()
	if o.dryRun {
		claim = func(fn func() error) error { return fn() }
	}

	// Each step reads the table under its claim, so what it commits is planned
	// against every cold write that committed before it, including one it waited for.
	for _, s := range steps(o) {
		if err := claim(func() error { return s(ctx, cat, schema, table, o) }); err != nil {
			return err
		}
	}
	return nil
}

// step is one maintenance pass over a table: compaction, snapshot expiry or
// orphan-file deletion.
type step func(ctx context.Context, cat *rest.Catalog, ns, tableName string, o runOpts) error

// steps lists the passes the flags enable, in the order run performs them:
// compaction always, then snapshot expiry and orphan-file deletion when asked for.
func steps(o runOpts) []step {
	s := []step{doCompaction}
	if o.expire {
		s = append(s, doExpire)
	}
	if o.orphans {
		s = append(s, doOrphans)
	}
	return s
}

// newClaimer returns a wrapper that runs fn under the bakery claim for icebergRef,
// plus a closer for the one PG connection every step shares. The connection
// opens on the first claim; a dry run takes no claim, so it opens none here
// (loadServerConfig already read the settings and the secret row).
func newClaimer(ctx context.Context, dsn, icebergRef string) (claim func(func() error) error, closeConn func()) {
	var conn *pgx.Conn
	claim = func(fn func() error) error {
		if conn == nil {
			c, err := pgx.Connect(ctx, dsn)
			if err != nil {
				return fmt.Errorf("connect postgres (bakery): %w", err)
			}
			conn = c
		}
		return withBakeryClaim(ctx, conn, icebergRef, fn)
	}
	return claim, func() {
		if conn != nil {
			_ = conn.Close(ctx)
		}
	}
}

// sizeText prints a size in MiB, or in bytes when it is below 1 MiB.
func sizeText(n int64) string {
	if n < 1<<20 {
		return fmt.Sprintf("%d bytes", n)
	}
	return fmt.Sprintf("%d MiB", n>>20)
}

// doCompaction plans + (unless dry-run) rewrites the planned files under one claim.
// Detection self-gates: an empty plan is a clean no-op.
func doCompaction(ctx context.Context, cat *rest.Catalog, ns, tableName string, o runOpts) error {
	tbl, plan, err := planCompaction(ctx, cat, ns, tableName, o.targetSize)
	if err != nil {
		return err
	}
	if plan.skipped != "" {
		// Refusing beats rewriting: a rewrite that cannot keep the file order
		// scrambles the layout its queries prune on, and says nothing about it.
		// File count stops being bounded until the cause is fixed, so this is
		// loud and names the cause.
		fmt.Fprintf(os.Stderr, "compactor: %s.%s NOT compacted: %s. Fix %s or unset it; "+
			"file count is unbounded until then\n", ns, tableName, plan.skipped, sortKeyProp)
		return nil
	}
	if len(plan.groups) == 0 {
		fmt.Fprintf(os.Stderr, "compactor: %s.%s — nothing to compact (%d files scanned)\n",
			ns, tableName, plan.plan.TotalInputFiles)
		return nil
	}
	var files int
	var in int64
	for _, g := range plan.groups {
		files += len(g.Tasks)
		in += g.TotalSizeBytes
	}
	fmt.Fprintf(os.Stderr, "compactor: %s.%s — %d group(s), %d of %d files to rewrite (%d MiB in), "+
		"target %s from %s, %d partition(s) rewritten whole\n",
		ns, tableName, len(plan.groups), files, plan.plan.TotalInputFiles, in>>20,
		sizeText(plan.target), plan.targetFrom, plan.whole)
	if o.dryRun {
		return nil
	}
	res, err := rewrite(ctx, tbl, plan)
	if err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "compactor: %s.%s — compacted: %d files -> %d (%d MiB -> %d MiB), %d delete file(s) dropped\n",
		ns, tableName, res.RemovedDataFiles, res.AddedDataFiles, res.BytesBefore>>20, res.BytesAfter>>20,
		res.RemovedPositionDeleteFiles)
	return nil
}

// doExpire expires the snapshots --expire-older-than and --expire-retain-last select, under a
// claim; in dry-run it reports what the same expiry would do.
func doExpire(ctx context.Context, cat *rest.Catalog, ns, tableName string, o runOpts) error {
	tbl, err := loadTable(ctx, cat, ns, tableName)
	if err != nil {
		return err
	}
	expired, kept, err := expireSnapshots(ctx, tbl, o.retainLast, o.olderThan, !o.keepFiles, o.dryRun)
	if err != nil {
		return err
	}
	if o.dryRun {
		fmt.Fprintf(os.Stderr, "compactor: %s.%s: %d snapshot(s); would expire %d and keep %d\n",
			ns, tableName, expired+kept, expired, kept)
		return nil
	}
	fmt.Fprintf(os.Stderr, "compactor: %s.%s: expired %d snapshot(s), kept %d\n",
		ns, tableName, expired, kept)
	return nil
}

// doOrphans deletes orphan files older than --orphan-age under a claim (dry-run reports only).
func doOrphans(ctx context.Context, cat *rest.Catalog, ns, tableName string, o runOpts) error {
	tbl, err := loadTable(ctx, cat, ns, tableName)
	if err != nil {
		return err
	}
	if o.dryRun {
		n, derr := deleteOrphans(ctx, tbl, o.orphanAge, true)
		if derr != nil {
			return derr
		}
		fmt.Fprintf(os.Stderr, "compactor: %s.%s — %d orphan file(s) older than %s would be deleted\n",
			ns, tableName, n, o.orphanAge)
		return nil
	}
	deleted, err := deleteOrphans(ctx, tbl, o.orphanAge, false)
	if err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "compactor: %s.%s — deleted %d orphan file(s) older than %s\n",
		ns, tableName, deleted, o.orphanAge)
	return nil
}
