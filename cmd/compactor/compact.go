package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"iter"
	"slices"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/compute"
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
	groups  []table.CompactionTaskGroup
	plan    compaction.Plan
	sorted  bool                // the table declares a sort key: merge, do not concatenate
	sortKey iceberg.NestedField // the column to merge on, when sorted
	keep    map[string]bool     // delete files that also apply to a data file the plan leaves out (see keptDeletes)
	skipped string              // non-empty: why the rewrite must leave this table alone
}

// sortKeyProp names the column a table's data files are ordered by. Set it on
// tables whose query speed depends on row-group pruning; a table without it is
// rewritten as it arrives, with no ordering step.
//
// With it, a rewrite merges each group on that column rather than appending its
// files, so every output row group spans adjacent key values and its statistics
// stay useful. Row group *size* is a separate property: iceberg-go cuts groups
// only by write.parquet.row-group-limit (a row count, default 1,048,576) and
// never reads write.parquet.row-group-size-bytes, so a table that wants small
// groups sets the row-count property too.
const sortKeyProp = "coldfront.sort-key"

// sortField returns the schema field named by sortKeyProp. The bool is false when
// the property is absent, which is not an error: an unsorted table has no order
// to preserve. A property naming a column that is not in the schema IS an error,
// because rewriting anyway would scramble the layout it was meant to protect.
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
// nothing it names is left and scans stop reading it. A sorted table's groups
// are merged in memory (see mergeGroup), and only the planner bounds a group by
// the target size.
//
// This is the detection step: an empty plan.groups means there is nothing to
// rewrite, a clean no-op.
func planCompaction(ctx context.Context, cat catalog.Catalog, ns, name string, targetSize int64) (*table.Table, *planResult, error) {
	tbl, err := cat.LoadTable(ctx, catalog.ToIdentifier(ns, name))
	if err != nil {
		return nil, nil, loadTableErr(ns, name, err)
	}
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
	if !sorted {
		planned := rewrittenFiles(groups)
		byPartition := map[string]int{} // partition to the index of its group
		for _, t := range tasks {
			named := slices.ContainsFunc(t.DeleteFiles, func(d iceberg.DataFile) bool {
				return names(d, t.File.FilePath(), live)
			})
			if !named || planned[t.File.FilePath()] {
				continue
			}
			key := partitionKey(t.File)
			i, ok := byPartition[key]
			if !ok {
				i = len(groups)
				byPartition[key] = i
				groups = append(groups, table.CompactionTaskGroup{PartitionKey: key})
			}
			groups[i].Tasks = append(groups[i].Tasks, t)
			groups[i].TotalSizeBytes += t.File.FileSizeBytes()
		}
	}
	return tbl, &planResult{groups: groups, plan: plan, sorted: sorted, sortKey: sortKey,
		keep: keptDeletes(live, tasks, groups)}, nil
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

// filePathBoundID is the field id under which duckdb-iceberg 5edc45f0 writes the
// bounds of a position-delete file's file_path column. iceberg-go reads them
// under 2147483546, the id the Iceberg spec gives that column.
const filePathBoundID = 2147483646

// names reports whether position-delete file d names the data file at path. A
// delete file whose file_path bounds are equal and are the path of a data file
// of the table (live) names that file alone. Any other delete file counts as
// naming every data file it is attached to, which rewrites more files and
// loses no delete.
func names(d iceberg.DataFile, path string, live map[string]bool) bool {
	lower, upper := d.LowerBoundValues()[filePathBoundID], d.UpperBoundValues()[filePathBoundID]
	return !bytes.Equal(lower, upper) || !live[string(lower)] || string(lower) == path
}

// partitionKey identifies a data file's partition: its spec and its partition
// values, printed so that a NULL and each string differ.
func partitionKey(f iceberg.DataFile) string {
	return fmt.Sprintf("%d %#v", f.SpecID(), f.Partition())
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
// and commits it to the catalog. Each group goes through iceberg-go's own group
// executor, or through mergeGroup on a sorted table, and every delete file in
// p.keep stays in the table.
//
// A sorted table merges each group on its sort column instead of concatenating
// it. Concatenation preserves order only while a group's input ranges are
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
func rewrite(ctx context.Context, tbl *table.Table, p *planResult, targetSize int64) (*table.RewriteResult, error) {
	txn := tbl.NewTransaction()
	rw := txn.NewRewrite(nil)
	res := &table.RewriteResult{}
	dropped := map[string]bool{}

	for _, g := range p.groups {
		var gr table.CompactionGroupResult
		var err error
		if p.sorted {
			gr, err = mergeGroup(ctx, tbl, g, p.sortKey, targetSize)
		} else {
			gr, err = table.ExecuteCompactionGroup(ctx, tbl, g, table.WithCompactionTargetFileSize(targetSize),
				table.WithCompactionScanConcurrency(readWorkers(g, targetSize)))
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

// mergeGroup reads one group with its deletes applied, sorts it by field, and
// writes the result back as new data files. A group is bin-packed to the
// file-size target, so holding one is bounded by that target rather than by the
// table.
//
// It drives the same two halves iceberg-go's own group executor drives, with a
// sort between them, which is the interface its documentation points distributed
// coordinators at. Reading through Scan.ReadTasks applies the position deletes a
// cold UPDATE or DELETE left behind, and writing through WriteRecords produces
// files with field ids, statistics and the table's row-group limit. Neither is
// true of touching the Parquet directly.
func mergeGroup(ctx context.Context, tbl *table.Table, group table.CompactionTaskGroup,
	field iceberg.NestedField, targetSize int64) (table.CompactionGroupResult, error) {
	var zero table.CompactionGroupResult
	res := table.CompactionGroupResult{
		PartitionKey:   group.PartitionKey,
		SafePosDeletes: table.CollectSafePositionDeletes(group.Tasks),
		BytesBefore:    group.TotalSizeBytes,
	}
	for _, t := range group.Tasks {
		res.OldDataFiles = append(res.OldDataFiles, t.File)
	}

	unsorted, err := readGroupTable(ctx, tbl, group)
	if err != nil {
		return zero, err
	}
	if unsorted == nil {
		return res, nil // every row deleted: the files go and nothing replaces them
	}
	defer unsorted.Release()

	sorted, err := sortedByField(ctx, unsorted, field)
	if err != nil {
		return zero, fmt.Errorf("group %q: %w", group.PartitionKey, err)
	}
	defer sorted.Release()

	res.NewDataFiles, res.BytesAfter, err = writeSorted(ctx, tbl, sorted, targetSize)
	if err != nil {
		return zero, fmt.Errorf("write merged files for group %q: %w", group.PartitionKey, err)
	}
	return res, nil
}

// readGroupTable reads a group's tasks with their deletes applied into one Arrow
// table, released by the caller, or nil when the group holds no rows.
func readGroupTable(ctx context.Context, tbl *table.Table, group table.CompactionTaskGroup) (arrow.Table, error) {
	if len(group.Tasks) == 0 {
		return nil, nil
	}
	// One reader: the sort decides the order, so a concurrent read would only
	// shuffle its input to no effect.
	schema, records, err := tbl.Scan(table.WithMaxConcurrency(1)).ReadTasks(ctx, group.Tasks)
	if err != nil {
		return nil, fmt.Errorf("read group %q: %w", group.PartitionKey, err)
	}
	var batches []arrow.RecordBatch
	defer func() {
		for _, b := range batches {
			b.Release()
		}
	}()
	for rec, err := range records {
		if err != nil {
			return nil, fmt.Errorf("read group %q: %w", group.PartitionKey, err)
		}
		rec.Retain()
		batches = append(batches, rec)
	}
	if len(batches) == 0 {
		return nil, nil
	}
	return array.NewTableFromRecords(schema, batches), nil
}

// sortedByField returns the table's rows reordered ascending by field, in a new
// table released by the caller. Nulls sort last and therefore land together: a
// row another engine appended carries no assignment, and keeping those rows
// contiguous is what lets a probe read them in proportion to their own size
// instead of scattering them through every row group.
func sortedByField(ctx context.Context, unsorted arrow.Table, field iceberg.NestedField) (arrow.Table, error) {
	idx := unsorted.Schema().FieldIndices(field.Name)
	if len(idx) != 1 {
		return nil, fmt.Errorf("sort column %q is not a single column of the read schema", field.Name)
	}
	order, err := compute.SortIndicesTable(ctx, unsorted, []compute.SortKey{{
		ColumnIndex:   idx[0],
		Order:         compute.SortOrderAscending,
		NullPlacement: compute.SortNullsAtEnd,
	}})
	if err != nil {
		return nil, fmt.Errorf("sort by %q: %w", field.Name, err)
	}
	defer order.Release()

	taken, err := compute.Take(ctx, *compute.DefaultTakeOptions(),
		compute.NewDatumWithoutOwning(unsorted), compute.NewDatumWithoutOwning(order))
	if err != nil {
		return nil, fmt.Errorf("reorder by %q: %w", field.Name, err)
	}
	sorted := taken.(*compute.TableDatum).Value
	sorted.Retain()
	taken.Release()
	return sorted, nil
}

// writeSorted writes the table back through WriteRecords, clustered and
// bin-packed to targetSize, returning the new data files and their total size.
func writeSorted(ctx context.Context, tbl *table.Table, sorted arrow.Table, targetSize int64) ([]iceberg.DataFile, int64, error) {
	writeOpts := []table.WriteRecordOption{table.WithClusteredWrite(), table.WithTargetFileSize(targetSize)}
	rdr := array.NewTableReader(sorted, 0)
	defer rdr.Release()

	var (
		files []iceberg.DataFile
		size  int64
	)
	for df, err := range table.WriteRecords(ctx, tbl, sorted.Schema(), recordSeq(rdr), writeOpts...) {
		if err != nil {
			return nil, 0, err
		}
		files = append(files, df)
		size += df.FileSizeBytes()
	}
	return files, size, nil
}

// recordSeq adapts an Arrow table reader to the iterator WriteRecords consumes.
func recordSeq(rdr array.RecordReader) iter.Seq2[arrow.RecordBatch, error] {
	return func(yield func(arrow.RecordBatch, error) bool) {
		for rdr.Next() {
			if !yield(rdr.RecordBatch(), nil) {
				return
			}
		}
		if err := rdr.Err(); err != nil {
			yield(nil, err)
		}
	}
}
