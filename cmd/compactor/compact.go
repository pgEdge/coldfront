package main

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"iter"
	"math"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/compute"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/catalog"
	"github.com/apache/iceberg-go/catalog/rest"
	"github.com/apache/iceberg-go/table"
	"github.com/apache/iceberg-go/table/compaction"
)

// openCatalog connects to the Lakekeeper REST catalog for the deployment's
// warehouse, handing it the fileio credentials for the configured cold-store
// backend so the table's data files (s3://, gs://, abfs://) can be read+written.
func openCatalog(ctx context.Context, cfg *Config) (*rest.Catalog, error) {
	props, err := cfg.storageProps()
	if err != nil {
		return nil, err
	}
	return rest.NewCatalog(ctx, "lakekeeper", cfg.Iceberg.LakekeeperEndpoint,
		rest.WithWarehouseLocation(cfg.Iceberg.Warehouse),
		rest.WithAdditionalProps(props))
}

// planResult bundles the rewrite groups with the planner's summary (for logging
// and the no-op decision).
type planResult struct {
	groups     []table.CompactionTaskGroup
	plan       compaction.Plan
	sorted     bool                // the table declares a sort key: merge, do not concatenate
	sortKey    iceberg.NestedField // the column to merge on, when sorted
	keep       map[string]bool     // delete files that also apply to a data file the plan leaves out (see keptDeletes)
	skipped    string              // non-empty: why the rewrite must leave this table alone
	target     int64               // the output file size in bytes
	targetFrom string              // what set target (see targetOf)
	whole      int                 // the partitions rewritten whole (see rewriteWhole)
}

// sortKeyProp names the column a table's data files are ordered by. Set it on
// tables whose query speed depends on row-group pruning; a table without it is
// rewritten as it arrives, with no ordering step.
//
// With it, a rewrite orders a partition's rows on that column rather than
// appending its files, so every output row group spans adjacent key values and
// its statistics stay useful. Row group *size* is separate: iceberg-go starts a
// new group at write.parquet.row-group-limit rows (default 1,048,576) or once a
// group's written bytes reach write.parquet.row-group-size-bytes (default 128
// MiB).
const sortKeyProp = "coldfront.sort-key"

// sortField returns the schema field named by sortKeyProp. The bool is false when
// the property is absent, which is not an error: an unsorted table has no order
// to preserve. A property naming a column that is not in the schema IS an error,
// because rewriting anyway would scramble the layout it was meant to protect,
// and so is one naming a column that is not an int: the bands divide an int
// column's range, and on any other column one band would hold the partition.
//
// Only the leading column of a compound key matters here. Files are ordered by
// it; within one of its values a secondary key never straddles two files.
func sortField(props iceberg.Properties, sc *iceberg.Schema) (iceberg.NestedField, bool, error) {
	name, _, _ := strings.Cut(props[sortKeyProp], ",")
	name = strings.TrimSpace(name)
	if name == "" {
		return iceberg.NestedField{}, false, nil
	}
	field, ok := sc.FindFieldByName(name)
	if !ok {
		return iceberg.NestedField{}, false, fmt.Errorf(
			"%s names column %q, which the table schema does not have", sortKeyProp, name)
	}
	if !field.Type.Equals(iceberg.PrimitiveTypes.Int32) {
		return iceberg.NestedField{}, false, fmt.Errorf(
			"%s names column %q of type %s, and the compactor sorts only on an int column", sortKeyProp, name, field.Type)
	}
	return field, true, nil
}

// loadTableErr turns a LoadTable failure into the message the operator sees.
// A missing table is the one case worth rewording: the REST catalog's own text
// ("NoSuchTableException: Error getting tabular from catalog") names neither
// the table nor anything actionable. Every other cause keeps its cause chain,
// so a refused connection or a rejected credential still reads as itself.
func loadTableErr(ns, name string, err error) error {
	if errors.Is(err, catalog.ErrNoSuchTable) {
		return fmt.Errorf("table %q not found in catalog", ns+"."+name)
	}
	return fmt.Errorf("load table %s.%s: %w", ns, name, err)
}

// planCompaction loads the table, scans its current snapshot, and bin-packs the
// below-target data files into rewrite groups. On a table with no sort key, the
// data files that a position-delete file names (see names) and the planner
// leaves out are rewritten as well, whatever their size, in one more group per
// partition: the rewrite applies the deletes, so a delete file is dropped once
// nothing it names is left and scans stop reading it. On a sorted table, a
// partition with enough of its data out of order or deleted (see rewriteWhole)
// is rewritten whole instead of by the planner's groups. Every group of a
// sorted table is rewritten in key order (see rewriteBands).
//
// This is the detection step: an empty plan.groups means there is nothing to
// rewrite, a clean no-op.
func planCompaction(ctx context.Context, cat catalog.Catalog, ns, name string, targetSize int64) (*table.Table, *planResult, error) {
	tbl, err := cat.LoadTable(ctx, catalog.ToIdentifier(ns, name))
	if err != nil {
		return nil, nil, loadTableErr(ns, name, err)
	}
	targetSize, targetFrom := targetOf(targetSize, tbl.Properties())
	sortKey, sorted, err := sortField(tbl.Properties(), tbl.Schema())
	if err != nil {
		return tbl, &planResult{skipped: err.Error()}, nil
	}
	tasks, err := tbl.Scan().PlanFiles(ctx)
	if err != nil {
		return nil, nil, fmt.Errorf("plan files for %s.%s: %w", ns, name, err)
	}
	tasks, live := wholeFiles(tasks)

	cfg := compaction.DefaultConfig()
	cfg.TargetFileSizeBytes = targetSize
	cfg.MinFileSizeBytes = targetSize * 3 / 4 // a file >= 75% of target is "optimal"
	cfg.MaxFileSizeBytes = targetSize * 9 / 5 // and one > 180% is oversized
	if err := cfg.Validate(); err != nil {
		return nil, nil, fmt.Errorf("compaction config: %w", err)
	}
	plan, err := cfg.PlanCompaction(tasks)
	if err != nil {
		return nil, nil, fmt.Errorf("plan compaction for %s.%s: %w", ns, name, err)
	}

	groups := make([]table.CompactionTaskGroup, len(plan.Groups))
	for i, g := range plan.Groups {
		groups[i] = table.CompactionTaskGroup{
			PartitionKey:   g.PartitionKey,
			Tasks:          g.Tasks,
			TotalSizeBytes: g.TotalSizeBytes,
		}
	}
	var whole int
	if sorted {
		for _, p := range partitionGroups(tasks) {
			if rewriteWhole(p, sortKey, targetSize) {
				whole++
				groups = append(slices.DeleteFunc(groups, func(g table.CompactionTaskGroup) bool {
					return partitionKey(g.Tasks[0].File) == p.PartitionKey
				}), p)
			}
		}
	} else {
		planned := rewrittenFiles(groups)
		named := slices.DeleteFunc(slices.Clone(tasks), func(t table.FileScanTask) bool {
			return planned[t.File.FilePath()] || !slices.ContainsFunc(t.DeleteFiles, func(d iceberg.DataFile) bool {
				return names(d, t.File.FilePath(), live)
			})
		})
		groups = append(groups, partitionGroups(named)...)
	}
	return tbl, &planResult{groups: groups, plan: plan, sorted: sorted, sortKey: sortKey,
		keep: keptDeletes(live, tasks, groups), target: targetSize, targetFrom: targetFrom, whole: whole}, nil
}

// targetOf returns the output file size of a compaction and what set it: given,
// the size of --target-size-mb, when it is not zero, else the table's
// write.target-file-size-bytes when it reads as a number, else iceberg-go's
// default of 512 MiB.
func targetOf(given int64, props iceberg.Properties) (int64, string) {
	if given != 0 {
		return given, "--target-size-mb"
	}
	if size, err := strconv.ParseInt(props[table.WriteTargetFileSizeBytesKey], 10, 64); err == nil {
		return size, table.WriteTargetFileSizeBytesKey
	}
	return table.WriteTargetFileSizeBytesDefault, "iceberg-go's default"
}

// wholeFiles returns one task per data file, covering all of the file, and the
// set of those files' paths. PlanFiles returns a Parquet file larger than the
// table's read.split.target-size as one task per run of row groups, and a
// rewrite replaces files: a group lists each file once and reads all of it.
func wholeFiles(tasks []table.FileScanTask) ([]table.FileScanTask, map[string]bool) {
	live := map[string]bool{}
	var files []table.FileScanTask
	for _, t := range tasks {
		if live[t.File.FilePath()] {
			continue
		}
		live[t.File.FilePath()] = true
		t.Start, t.Length = 0, t.File.FileSizeBytes()
		files = append(files, t)
	}
	return files, live
}

// The field ids under which a position-delete file's file_path bounds are
// written: specFilePathID, the id the Iceberg spec gives that column, by
// duckdb-iceberg f979b5b2 (DuckDB v2.0.1) and iceberg-go, and duckdbFilePathID
// by duckdb-iceberg 5edc45f0 (DuckDB v1.5.4), whose delete files stay in a table
// until a compaction rewrites their data files.
const (
	specFilePathID   = 2147483546
	duckdbFilePathID = 2147483646
)

// names reports whether position-delete file d names the data file at path. A
// delete file whose file_path bounds are equal and are the path of a data file
// of the table (live) names that file alone. Any other delete file counts as
// naming every data file it is attached to, which rewrites more files and
// loses no delete.
func names(d iceberg.DataFile, path string, live map[string]bool) bool {
	named, ok := namedPath(d)
	return !ok || !live[named] || named == path
}

// namedPath returns the file_path bounds of position-delete file d, and whether
// they are equal, so that they name a single data file.
func namedPath(d iceberg.DataFile) (string, bool) {
	for _, id := range []int{specFilePathID, duckdbFilePathID} {
		if lower, ok := d.LowerBoundValues()[id]; ok {
			return string(lower), bytes.Equal(lower, d.UpperBoundValues()[id])
		}
	}
	return "", false
}

// liveBytes returns the part of a data file's size that its undeleted rows take,
// counting as deleted the rows of each delete file that names that file alone.
func liveBytes(t table.FileScanTask) int64 {
	var deleted int64
	for _, d := range t.DeleteFiles {
		if named, ok := namedPath(d); ok && named == t.File.FilePath() {
			deleted += d.Count()
		}
	}
	if rows := t.File.Count(); rows > 0 {
		return t.File.FileSizeBytes() - t.File.FileSizeBytes()*min(deleted, rows)/rows
	}
	return t.File.FileSizeBytes()
}

// partitionKey identifies a data file's partition: its spec and its partition
// values, printed so that a NULL and each string differ.
func partitionKey(f iceberg.DataFile) string {
	return fmt.Sprintf("%d %#v", f.SpecID(), f.Partition())
}

// partitionGroups returns the tasks in one group per partition, in the order
// each partition first appears.
func partitionGroups(tasks []table.FileScanTask) []table.CompactionTaskGroup {
	var groups []table.CompactionTaskGroup
	index := map[string]int{}
	for _, t := range tasks {
		key := partitionKey(t.File)
		i, ok := index[key]
		if !ok {
			i = len(groups)
			index[key] = i
			groups = append(groups, table.CompactionTaskGroup{PartitionKey: key})
		}
		groups[i].Tasks = append(groups[i].Tasks, t)
		groups[i].TotalSizeBytes += t.File.FileSizeBytes()
	}
	return groups
}

// keyRange returns the lowest lower bound and the highest upper bound that the
// files record for an int column. ok is false when no file records bounds for
// it.
func keyRange(tasks []table.FileScanTask, field iceberg.NestedField) (lo, hi int64, ok bool) {
	for _, t := range tasks {
		l, u, fok := fileRange(t.File, field)
		if !fok {
			continue
		}
		if !ok {
			lo, hi, ok = l, u, true
		}
		lo, hi = min(lo, l), max(hi, u)
	}
	return lo, hi, ok
}

// fileRange returns the bounds a data file records for an int column. ok is
// false when it records none, as for a column whose every value is NULL.
func fileRange(f iceberg.DataFile, field iceberg.NestedField) (lo, hi int64, ok bool) {
	lo, lok := intBound(f.LowerBoundValues(), field)
	hi, hok := intBound(f.UpperBoundValues(), field)
	return lo, hi, lok && hok
}

// intBound decodes a file's lower or upper bound for an int column.
func intBound(bounds map[int][]byte, field iceberg.NestedField) (int64, bool) {
	lit, err := iceberg.LiteralFromBytes(field.Type, bounds[field.ID])
	if err != nil {
		return 0, false
	}
	switch v := lit.(type) {
	case iceberg.Int32Literal:
		return int64(v), true
	}
	return 0, false
}

// wholeShare is the share of a large partition's live data, 1/wholeShare, that
// may lie outside its ordered run before the partition is rewritten whole (see
// rewriteWhole). Whole rewrites then cost about wholeShare bytes written per
// byte of new or deleted data, whatever the partition's size, and between
// rewrites a search can read up to that share of the partition in out-of-order
// data.
const wholeShare = 10

// rewriteWhole reports whether a partition of a sorted table is rewritten
// whole: whether the live data outside its longest ordered run (see
// orderedRun), together with its deleted rows (see liveBytes), reaches half the
// partition's live data when that is below the target size, and otherwise the
// target size or 1/wholeShare of the live data, whichever is larger. A file
// with no bounds for the key, whose rows are all unassigned, is neither in the
// run nor outside it, and counts only for its deleted rows.
// A rewritten partition is one ordered run with no deleted row, so the next
// plan leaves it alone until writes add to either.
func rewriteWhole(g table.CompactionTaskGroup, field iceberg.NestedField, targetSize int64) bool {
	var spans []keySpan
	var live, ranged, dead int64
	for _, t := range g.Tasks {
		l := liveBytes(t)
		dead, live = dead+t.File.FileSizeBytes()-l, live+l
		if lo, hi, ok := fileRange(t.File, field); ok {
			spans = append(spans, keySpan{lo, hi, l})
			ranged += l
		}
	}
	out := ranged - orderedRun(spans) + dead
	return out > 0 && out >= max(min(targetSize, live/2), live/wholeShare)
}

// keySpan is a data file's key range and the bytes of its live rows.
type keySpan struct{ lo, hi, bytes int64 }

// orderedRun returns the bytes of the largest set of files whose key ranges
// share at most a boundary value: the partition's longest ordered run. A probe
// reads about one row group of each run per probed key value. The set comes
// from weighted interval scheduling over the spans, ordered by upper bound.
func orderedRun(spans []keySpan) int64 {
	slices.SortFunc(spans, func(a, b keySpan) int { return cmp.Or(cmp.Compare(a.hi, b.hi), cmp.Compare(a.lo, b.lo)) })
	best := make([]int64, len(spans)+1) // best[i]: the longest run of the first i spans
	for i, s := range spans {
		before := sort.Search(i, func(j int) bool { return spans[j].hi > s.lo })
		best[i+1] = max(best[i], best[before]+s.bytes)
	}
	return best[len(spans)]
}

// readWorkers returns the number of scan workers that read a group: one for a
// group larger than the target file size, and zero, iceberg-go's default of one
// per CPU, for any other. Each worker can hold the decoded batches of a whole
// file while an earlier file is returned. The size planner packs a group up to
// the target, which bounds that, and a group of files rewritten for their
// deletes has no such bound.
func readWorkers(g table.CompactionTaskGroup, targetSize int64) int {
	if g.TotalSizeBytes > targetSize {
		return 1
	}
	return 0
}

// rewrittenFiles returns the paths of the data files the groups rewrite.
func rewrittenFiles(groups []table.CompactionTaskGroup) map[string]bool {
	paths := map[string]bool{}
	for _, g := range groups {
		for _, t := range g.Tasks {
			paths[t.File.FilePath()] = true
		}
	}
	return paths
}

// keptDeletes returns the delete files a rewrite of groups must leave in place:
// every one that names (see names) a data file no group rewrites. iceberg-go
// removes each delete file attached to a file it rewrites and leaves it to the
// caller to keep one that still applies to a file outside the rewrite.
// duckdb-iceberg 5edc45f0, the DuckDB 1.5 line the base image builds, writes no
// referenced_data_file for a v2 delete file, so iceberg-go attaches it to every
// data file of its partition, and a partition rewritten only in part would lose
// the deletes of the files left in it. duckdb-iceberg's line for DuckDB 2.0
// writes referenced_data_file, which ties each delete file to the one data file
// it names.
func keptDeletes(live map[string]bool, tasks []table.FileScanTask, groups []table.CompactionTaskGroup) map[string]bool {
	rewritten := rewrittenFiles(groups)
	kept := map[string]bool{}
	for _, t := range tasks {
		if rewritten[t.File.FilePath()] {
			continue
		}
		for _, d := range t.DeleteFiles {
			if names(d, t.File.FilePath(), live) {
				kept[d.FilePath()] = true
			}
		}
	}
	return kept
}

// rewrite executes the planned compaction as a single atomic rewrite snapshot
// and commits it to the catalog. A table with no sort key rewrites each group
// through iceberg-go's own group executor, a sorted table each group by bands
// (see rewriteBands), and every delete file in p.keep stays in the table.
//
// A sorted table rewrites a group in key order instead of concatenating its
// files. Concatenation preserves order only while the files' ranges are
// disjoint, which is true of a table built by one sorted pass and false as soon
// as writes land clustered: a batch cold write orders its own rows, so each new
// file spans the whole of key space and appending two of them interleaves two
// sorted runs. The cost of that is a run count, and a probe reads at least one
// row group per run, so bounding file count without merging the runs bounds the
// wrong thing.
//
// MUST be called while the bakery claim for this table is held (see
// withBakeryClaim): iceberg-go commits straight to Lakekeeper, so the held claim
// is what serializes this against concurrent cold writers (no 409). Because
// iceberg-go has no bakery-aware re-stamp patch, the claim is held across the
// WHOLE read->rewrite->commit so the commit's parent snapshot is captured under
// the claim, the stock-ordering discipline proved safe in docs/formal
// (Bakery.cfg).
func rewrite(ctx context.Context, tbl *table.Table, p *planResult) (*table.RewriteResult, error) {
	txn := tbl.NewTransaction()
	rw := txn.NewRewrite(nil)
	res := &table.RewriteResult{}
	dropped := map[string]bool{}

	for _, g := range p.groups {
		var gr table.CompactionGroupResult
		var err error
		if p.sorted {
			gr, err = rewriteBands(ctx, tbl, g, p.sortKey, p.target)
		} else {
			gr, err = table.ExecuteCompactionGroup(ctx, tbl, g, table.WithCompactionTargetFileSize(p.target),
				table.WithCompactionScanConcurrency(readWorkers(g, p.target)))
		}
		if err != nil {
			return nil, fmt.Errorf("rewrite data files: %w", err)
		}
		// iceberg-go offers a delete file with every group that holds a file it
		// is attached to, and the rewrite commit refuses one listed twice.
		gr.SafePosDeletes = slices.DeleteFunc(gr.SafePosDeletes, func(d iceberg.DataFile) bool {
			return p.keep[d.FilePath()] || dropped[d.FilePath()]
		})
		for _, d := range gr.SafePosDeletes {
			dropped[d.FilePath()] = true
		}
		rw.ApplyResult(gr)
		res.RewrittenGroups++
		res.AddedDataFiles += len(gr.NewDataFiles)
		res.RemovedDataFiles += len(gr.OldDataFiles)
		res.RemovedPositionDeleteFiles += len(gr.SafePosDeletes)
		res.BytesBefore += gr.BytesBefore
		res.BytesAfter += gr.BytesAfter
	}
	if err := rw.Commit(ctx); err != nil {
		return nil, fmt.Errorf("stage rewrite: %w", err)
	}
	if _, err := txn.Commit(ctx); err != nil {
		return nil, fmt.Errorf("commit rewrite: %w", err)
	}
	return res, nil
}

// rewriteBands rewrites a group of a sorted table in key order, one band of key
// values at a time, so that its files cover consecutive, disjoint key ranges.
// Each band reads only the files that can hold its keys (see keyBand.tasks),
// with its range as the scan's row filter, which skips every row group whose
// statistics fall outside it and applies the group's deletes, then sorts the
// rows in memory. The bands divide the key range that the files' bounds
// report into equal parts, one for about every targetSize bytes of the group's
// undeleted rows, so a rewrite holds about one band in memory whatever the
// group's size, and the writer cuts files at the target across bands.
func rewriteBands(ctx context.Context, tbl *table.Table, g table.CompactionTaskGroup,
	field iceberg.NestedField, targetSize int64) (table.CompactionGroupResult, error) {
	res := table.CompactionGroupResult{PartitionKey: g.PartitionKey, BytesBefore: g.TotalSizeBytes,
		SafePosDeletes: table.CollectSafePositionDeletes(g.Tasks)}
	for _, t := range g.Tasks {
		res.OldDataFiles = append(res.OldDataFiles, t.File)
	}
	keyBands := bands(g, field, targetSize)
	// Every band has the same projection, so the first band's scan gives the
	// schema of all of them. The scan reads nothing until its records are ranged.
	schema, _, err := bandScan(tbl, keyBands[0].filter(field)).ReadTasks(ctx, g.Tasks)
	if err != nil {
		return res, fmt.Errorf("group %q: %w", g.PartitionKey, err)
	}
	for f, err := range table.WriteRecords(ctx, tbl, schema, sortedBands(ctx, tbl, g.Tasks, keyBands, field),
		table.WithClusteredWrite(), table.WithTargetFileSize(targetSize), table.WithRecordBatchBufferSize(1)) {
		if err != nil {
			return res, fmt.Errorf("group %q: %w", g.PartitionKey, err)
		}
		res.NewDataFiles = append(res.NewDataFiles, f)
		res.BytesAfter += f.FileSizeBytes()
	}
	return res, nil
}

// bands returns a group's bands, in key order (see rewriteBands), one for about
// every targetSize bytes of the group's undeleted rows (see liveBytes). Rows with
// a NULL key follow them (see sortedBands).
func bands(g table.CompactionTaskGroup, field iceberg.NestedField, targetSize int64) []keyBand {
	lower := int64(math.MinInt64)
	var out []keyBand
	if lo, hi, ok := keyRange(g.Tasks, field); ok {
		var live int64
		for _, t := range g.Tasks {
			live += liveBytes(t)
		}
		n := min(max((live+targetSize-1)/targetSize, 1), hi-lo+1)
		width := (hi - lo + n) / n
		for cut := lo + width; cut <= hi; cut += width {
			out = append(out, keyBand{lower, cut})
			lower = cut
		}
	}
	return append(out, keyBand{lower, math.MaxInt64})
}

// keyBand is a band's range of key values, from lo up to but not including hi.
// The first band starts at math.MinInt64 and the last ends at math.MaxInt64, so
// a row outside the range the files' bounds report still falls in one.
type keyBand struct{ lo, hi int64 }

// filter returns the row filter that keeps the rows whose key is in the band.
func (b keyBand) filter(field iceberg.NestedField) iceberg.BooleanExpression {
	ref := iceberg.Reference(field.Name)
	var f iceberg.BooleanExpression = iceberg.NotNull(ref)
	if b.lo != math.MinInt64 {
		f = iceberg.GreaterThanEqual(ref, b.lo)
	}
	if b.hi != math.MaxInt64 {
		f = iceberg.NewAnd(f, iceberg.LessThan(ref, b.hi))
	}
	return f
}

// tasks returns the tasks whose files can hold a key of the band: those whose
// bounds for the key overlap it, and those that record no bounds unless they
// record every row's key as NULL. A scan opens every file it is given, before
// it skips row groups.
func (b keyBand) tasks(tasks []table.FileScanTask, field iceberg.NestedField) []table.FileScanTask {
	return slices.DeleteFunc(slices.Clone(tasks), func(t table.FileScanTask) bool {
		if lo, hi, ok := fileRange(t.File, field); ok {
			return hi < b.lo || lo >= b.hi
		}
		nulls, ok := t.File.NullValueCounts()[field.ID]
		return ok && nulls == t.File.Count()
	})
}

// bandScan returns a scan of the rows of tbl that filter keeps, read by one
// worker: each worker can hold the decoded rows of a whole file, and the rows
// with a NULL key go to the writer as they are read, however many there are.
// DuckDB (v2.0.1) writes a column chunk as data pages of up to 100 MB
// uncompressed, and a clustered table's 2048-row chunk of a vector column
// holds 2048 x dimensions x 4 bytes, above the Parquet reader's default limit
// of 64 MiB compressed beyond 8,192 dimensions (pgvector stores 16,000). The
// limits are raised to the most a page can hold: Parquet records a page's
// size as an int32.
func bandScan(tbl *table.Table, filter iceberg.BooleanExpression) *table.Scan {
	limit := strconv.Itoa(math.MaxInt32)
	return tbl.Scan(table.WithRowFilter(filter), table.WithMaxConcurrency(1), table.WithOptions(iceberg.Properties{
		table.ParquetMaxCompressedPageSizeBytesKey:   limit,
		table.ParquetMaxUncompressedPageSizeBytesKey: limit,
	}))
}

// sortRows is the number of rows of a sorted band that go to the writer in one
// batch, which bounds the sorted copy of a band held at once.
const sortRows = 8192

// sortedBands yields the rows of each band in key order, one band at a time,
// then the rows whose key is NULL, read from the files that do not record a
// NULL count of zero for the key. Those rows have no order among themselves, so
// they go to the writer as the scan yields them, however many there are.
func sortedBands(ctx context.Context, tbl *table.Table, tasks []table.FileScanTask,
	keyBands []keyBand, field iceberg.NestedField) iter.Seq2[arrow.RecordBatch, error] {
	return func(yield func(arrow.RecordBatch, error) bool) {
		for _, b := range keyBands {
			band, err := readBand(ctx, tbl, b.tasks(tasks, field), b.filter(field))
			if err != nil {
				yield(nil, fmt.Errorf("read band: %w", err))
				return
			}
			if band == nil {
				continue
			}
			more := yieldSorted(ctx, band, field, yield)
			band.Release()
			if !more {
				return
			}
		}
		withNulls := slices.DeleteFunc(slices.Clone(tasks), func(t table.FileScanTask) bool {
			nulls, ok := t.File.NullValueCounts()[field.ID]
			return ok && nulls == 0
		})
		_, records, err := bandScan(tbl, iceberg.IsNull(iceberg.Reference(field.Name))).ReadTasks(ctx, withNulls)
		if err != nil {
			yield(nil, fmt.Errorf("read band: %w", err))
			return
		}
		for rec, err := range records {
			if err != nil {
				yield(nil, fmt.Errorf("read band: %w", err))
				return
			}
			if !yield(rec, nil) {
				return
			}
		}
	}
}

// readBand reads the rows of tasks that filter keeps into one record batch, or
// returns nil when filter keeps none.
func readBand(ctx context.Context, tbl *table.Table, tasks []table.FileScanTask,
	filter iceberg.BooleanExpression) (arrow.RecordBatch, error) {
	schema, records, err := bandScan(tbl, filter).ReadTasks(ctx, tasks)
	if err != nil {
		return nil, err
	}
	var batches []arrow.RecordBatch
	defer func() {
		for _, b := range batches {
			b.Release()
		}
	}()
	var rows int64
	for rec, err := range records {
		if err != nil {
			return nil, err
		}
		batches = append(batches, rec)
		rows += rec.NumRows()
	}
	if rows == 0 {
		return nil, nil
	}
	cols := make([]arrow.Array, schema.NumFields())
	for i := range cols {
		chunks := make([]arrow.Array, len(batches))
		for j, b := range batches {
			chunks[j] = b.Column(i)
		}
		col, err := array.Concatenate(chunks, memory.DefaultAllocator)
		if err != nil {
			return nil, err
		}
		defer col.Release()
		cols[i] = col
	}
	return array.NewRecordBatch(schema, cols, rows), nil
}

// yieldSorted yields band's rows in field's order, sortRows at a time, and
// reports whether the consumer wants more.
func yieldSorted(ctx context.Context, band arrow.RecordBatch, field iceberg.NestedField,
	yield func(arrow.RecordBatch, error) bool) bool {
	order, err := compute.SortIndicesArray(ctx, band.Column(band.Schema().FieldIndices(field.Name)[0]),
		compute.SortKey{Order: compute.SortOrderAscending})
	if err != nil {
		yield(nil, fmt.Errorf("sort band: %w", err))
		return false
	}
	defer order.Release()
	for i := int64(0); i < band.NumRows(); i += sortRows {
		idx := array.NewSlice(order, i, min(i+sortRows, band.NumRows()))
		taken, err := compute.Take(ctx, *compute.DefaultTakeOptions(),
			compute.NewDatumWithoutOwning(band), compute.NewDatumWithoutOwning(idx))
		idx.Release()
		if err != nil {
			yield(nil, fmt.Errorf("sort band: %w", err))
			return false
		}
		// WriteRecords releases each batch it consumes.
		if !yield(taken.(*compute.RecordDatum).Value, nil) {
			return false
		}
	}
	return true
}
