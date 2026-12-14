package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/catalog"
	iceio "github.com/apache/iceberg-go/io"
	"github.com/apache/iceberg-go/table"
)

func testSchema() *iceberg.Schema {
	return iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64},
		iceberg.NestedField{ID: 2, Name: "list", Type: iceberg.PrimitiveTypes.Int32},
		iceberg.NestedField{ID: 3, Name: "label", Type: iceberg.PrimitiveTypes.String},
	)
}

func TestSortField(t *testing.T) {
	sc := testSchema()
	tests := []struct {
		name    string
		props   iceberg.Properties
		wantID  int
		wantOK  bool
		wantErr bool
	}{
		{name: "absent leaves compaction alone", props: iceberg.Properties{}},
		{name: "nil props", props: nil},
		{name: "blank is absent", props: iceberg.Properties{sortKeyProp: "  "}},
		{name: "single column", props: iceberg.Properties{sortKeyProp: "list"}, wantID: 2, wantOK: true},
		// Only the leading column orders files: within one list value the
		// secondary key never straddles two files.
		{name: "compound key uses the first", props: iceberg.Properties{sortKeyProp: "list, id"}, wantID: 2, wantOK: true},
		// A key naming a column that is not there is a misconfiguration, and
		// rewriting anyway would scramble the layout it was meant to protect.
		{name: "unknown column errors", props: iceberg.Properties{sortKeyProp: "nope"}, wantErr: true},
		// The bands divide the range of an int column; on any other column a
		// rewrite would hold the whole partition in one band.
		{name: "a long column errors", props: iceberg.Properties{sortKeyProp: "id"}, wantErr: true},
		{name: "a string column errors", props: iceberg.Properties{sortKeyProp: "label"}, wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			field, ok, err := sortField(tt.props, sc)
			if (err != nil) != tt.wantErr {
				t.Fatalf("err = %v, wantErr = %v", err, tt.wantErr)
			}
			if ok != tt.wantOK {
				t.Fatalf("ok = %v, want %v", ok, tt.wantOK)
			}
			if ok && field.ID != tt.wantID {
				t.Errorf("field.ID = %d, want %d", field.ID, tt.wantID)
			}
		})
	}
}

func TestLoadTableErr_OtherErrorsPassThrough(t *testing.T) {
	// Anything else keeps its cause: a connection refused or a 401 must not be
	// reported as a missing table.
	raw := errors.New("connection refused")
	got := loadTableErr("public", "events", raw)
	if !errors.Is(got, raw) {
		t.Errorf("cause not preserved: %v", got)
	}
	if got.Error() == `table "public.events" not found in catalog` {
		t.Error("non-404 error was reported as a missing table")
	}
}

// deleteFile builds a position-delete manifest entry in the given partition,
// with the given lower and upper file_path bounds under field id id (one value
// is both).
func deleteFile(t *testing.T, spec iceberg.PartitionSpec, path string, partition map[int]any, id int, bounds ...string) iceberg.DataFile {
	t.Helper()
	b, err := iceberg.NewDataFileBuilder(spec, iceberg.EntryContentPosDeletes, path, iceberg.ParquetFile,
		partition, nil, nil, 1, 100)
	if err != nil {
		t.Fatal(err)
	}
	if len(bounds) > 0 {
		b.LowerBoundValues(map[int][]byte{id: []byte(bounds[0])}).
			UpperBoundValues(map[int][]byte{id: []byte(bounds[len(bounds)-1])})
	}
	return b.Build()
}

// dataFile builds a data-file manifest entry in the given partition.
func dataFile(t *testing.T, spec iceberg.PartitionSpec, path string, partition map[int]any) iceberg.DataFile {
	t.Helper()
	b, err := iceberg.NewDataFileBuilder(spec, iceberg.EntryContentData, path, iceberg.ParquetFile,
		partition, nil, nil, 10, 1000)
	if err != nil {
		t.Fatal(err)
	}
	return b.Build()
}

// The engine writes a position-delete file's file_path bounds under DuckDB's own
// field id, which iceberg-go does not read, so to the planner those files have
// no bounds. PlanFiles must then attach each one to the data files of its own
// partition alone, the scope the Iceberg spec gives a position delete. A delete
// file attached across partitions sits in two rewrite groups, which the rewrite
// commit refuses, and rewriting one partition would remove the other's delete
// file and bring its deleted rows back.
func TestPlanFiles_ScopesPositionDeletesToPartition(t *testing.T) {
	byList := iceberg.NewPartitionSpec(iceberg.PartitionField{SourceIDs: []int{2}, FieldID: 1000,
		Name: "list", Transform: iceberg.IdentityTransform{}})
	ctx, tbl, cat := localTable(t, nil, catalog.WithPartitionSpec(&byList))
	spec := tbl.Spec()
	key := spec.Field(0).FieldID

	txn := tbl.NewTransaction()
	rd := txn.NewRowDelta(nil)
	for _, list := range []int32{1, 2} {
		dir := fmt.Sprintf("%s/data/list=%d/", tbl.Location(), list)
		rd.AddRows(dataFile(t, spec, dir+"data.parquet", map[int]any{key: list}))
		rd.AddDeletes(deleteFile(t, spec, dir+"deletes.parquet", map[int]any{key: list}, duckdbFilePathID, dir+"data.parquet"))
	}
	if err := rd.Commit(ctx); err != nil {
		t.Fatalf("stage row delta: %v", err)
	}
	committed, err := txn.Commit(ctx)
	if err != nil {
		t.Fatalf("commit row delta: %v", err)
	}

	tasks, err := committed.Scan().PlanFiles(ctx)
	if err != nil {
		t.Fatalf("plan files: %v", err)
	}
	if len(tasks) != 2 {
		t.Fatalf("planned %d tasks, want 2", len(tasks))
	}
	for _, task := range tasks {
		want := strings.TrimSuffix(task.File.FilePath(), "data.parquet") + "deletes.parquet"
		if len(task.DeleteFiles) != 1 || task.DeleteFiles[0].FilePath() != want {
			t.Errorf("%s has %d delete files, want %s alone", task.File.FilePath(), len(task.DeleteFiles), want)
		}
	}

	// A compaction rewrites the two files, each named by its partition's delete
	// file, in a group per partition.
	_, plan, err := planCompaction(ctx, cat, "ns", "t", 128<<20)
	if err != nil || len(plan.groups) != 2 {
		t.Errorf("plan %v (%v), want one group per partition", plan, err)
	}
}

// duckdb-iceberg writes no referenced_data_file for a delete file, so iceberg-go
// attaches the delete file of the large file below to the five small files of
// its partition as well. Rewriting the small files must keep it, or the large
// file's deleted rows come back; rewriting every file may drop it. A second
// delete file, of the small file s1, goes with s1.
func TestKeptDeletes_KeepsADeleteFileThatAppliesToAFileLeftOut(t *testing.T) {
	spec := *iceberg.UnpartitionedSpec
	file := func(name string) string { return "s3://b/t/data/" + name + ".parquet" }
	del := deleteFile(t, spec, "s3://b/t/data/deletes.parquet", nil, duckdbFilePathID, file("large"))
	ofSmall := deleteFile(t, spec, "s3://b/t/data/deletes-s1.parquet", nil, duckdbFilePathID, file("s1"))
	live := map[string]bool{}
	task := func(name string) table.FileScanTask {
		live[file(name)] = true
		return table.FileScanTask{File: dataFile(t, spec, file(name), nil),
			DeleteFiles: []iceberg.DataFile{del, ofSmall}}
	}
	small := []table.FileScanTask{task("s1"), task("s2"), task("s3"), task("s4"), task("s5")}
	all := append([]table.FileScanTask{task("large")}, small...)

	kept := keptDeletes(live, all, []table.CompactionTaskGroup{{Tasks: small}})
	if !kept[del.FilePath()] {
		t.Error("the delete file of the large file left out of the rewrite was not kept")
	}
	if kept[ofSmall.FilePath()] {
		t.Error("the delete file of the rewritten file s1 was kept")
	}
	if kept := keptDeletes(live, all, []table.CompactionTaskGroup{{Tasks: all}}); len(kept) != 0 {
		t.Errorf("kept %v with every data file rewritten, want none", kept)
	}
}

// A delete file whose equal file_path bounds are a data file's path names that
// file alone. One with other bounds, or none, names every data file.
func TestNames(t *testing.T) {
	spec := *iceberg.UnpartitionedSpec
	a, b, c := "s3://b/t/data/a.parquet", "s3://b/t/data/b.parquet", "s3://b/t/data/c.parquet"
	live := map[string]bool{a: true, b: true, c: true}
	for _, tc := range []struct {
		bounds []string
		want   bool
	}{
		{[]string{a}, true},
		{[]string{b}, false},
		{[]string{b, c}, true},
		{[]string{"s3://b/t/da"}, true},
		{[]string{"s3://b/t/data/gone.parquet"}, true},
		{nil, true},
	} {
		// The bounds under the spec's id (duckdb-iceberg f979b5b2) or under
		// duckdb-iceberg 5edc45f0's.
		for _, id := range []int{specFilePathID, duckdbFilePathID} {
			d := deleteFile(t, spec, "s3://b/t/data/deletes.parquet", nil, id, tc.bounds...)
			if got := names(d, a, live); got != tc.want {
				t.Errorf("bounds %q under %d: names = %v, want %v", tc.bounds, id, got, tc.want)
			}
		}
	}
}

// addedFile returns the path of the table's one data file that is not among
// known.
func addedFile(t *testing.T, ctx context.Context, tbl *table.Table, known ...string) string {
	t.Helper()
	for _, task := range planFiles(t, ctx, tbl) {
		if !slices.Contains(known, task.File.FilePath()) {
			return task.File.FilePath()
		}
	}
	t.Fatal("no data file besides the known ones")
	return ""
}

// planFiles returns the scan tasks of the table's current snapshot.
func planFiles(t *testing.T, ctx context.Context, tbl *table.Table) []table.FileScanTask {
	t.Helper()
	tasks, err := tbl.Scan().PlanFiles(ctx)
	if err != nil {
		t.Fatalf("plan files: %v", err)
	}
	return tasks
}

// commitDeleteFile commits a position-delete file for rows pos of a data file the
// way duckdb-iceberg 5edc45f0 does: with no referenced_data_file and the data
// file's path as its file_path bounds under duckdbFilePathID, so PlanFiles
// attaches it to every data file of its partition.
func commitDeleteFile(t *testing.T, ctx context.Context, tbl *table.Table, dataFilePath string, pos ...int64) *table.Table {
	t.Helper()
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatalf("commit delete file: %v", err)
		}
	}
	sc, err := table.SchemaToArrowSchema(iceberg.PositionalDeleteSchema, nil, true, false)
	check(err)
	bld := array.NewRecordBuilder(memory.DefaultAllocator, sc)
	defer bld.Release()
	for _, p := range pos {
		bld.Field(0).(*array.StringBuilder).Append(dataFilePath)
		bld.Field(1).(*array.Int64Builder).Append(p)
	}
	rec := bld.NewRecordBatch()
	defer rec.Release()
	at := array.NewTableFromRecords(sc, []arrow.RecordBatch{rec})
	defer at.Release()
	var buf bytes.Buffer
	check(pqarrow.WriteTable(at, &buf, 1, nil, pqarrow.DefaultWriterProps()))

	fs, err := tbl.FS(ctx)
	check(err)
	path := fmt.Sprintf("%s/data/deletes-%d.parquet", tbl.Location(), len(tbl.Metadata().Snapshots()))
	check(fs.(iceio.WriteFileIO).WriteFile(ctx, path, buf.Bytes()))
	b, err := iceberg.NewDataFileBuilder(tbl.Spec(), iceberg.EntryContentPosDeletes, path, iceberg.ParquetFile,
		nil, nil, nil, int64(len(pos)), int64(buf.Len()))
	check(err)
	b.LowerBoundValues(map[int][]byte{duckdbFilePathID: []byte(dataFilePath)}).
		UpperBoundValues(map[int][]byte{duckdbFilePathID: []byte(dataFilePath)})
	txn := tbl.NewTransaction()
	rd := txn.NewRowDelta(nil)
	rd.AddDeletes(b.Build())
	check(rd.Commit(ctx))
	out, err := txn.Commit(ctx)
	check(err)
	return out
}

// compact plans and commits the compaction of the test table for the given
// target file size, and checks that it leaves no delete file attached. It
// returns the plan and the compacted table's list column in ascending order.
func compact(t *testing.T, ctx context.Context, cat catalog.Catalog, target int64) (*planResult, []int32) {
	t.Helper()
	tbl, plan, err := planCompaction(ctx, cat, "ns", "t", target)
	if err != nil {
		t.Fatalf("plan: %v", err)
	}
	if _, err := rewrite(ctx, tbl, plan); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if tbl, err = cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t")); err != nil {
		t.Fatalf("reload: %v", err)
	}
	for _, task := range planFiles(t, ctx, tbl) {
		if len(task.DeleteFiles) != 0 {
			t.Errorf("%s still has a delete file attached", task.File.FilePath())
		}
	}
	rows := readColumn(t, ctx, tbl)
	slices.Sort(rows)
	return plan, rows
}

// Three data files of two row groups each, which PlanFiles returns as two tasks
// per file, with a delete file for a row of the first and another for a row of
// the second, each attached to all three files. The rewrite replaces the two
// named files once, in one group, with the deletes applied, leaves the third
// file alone and drops the delete files.
func TestCompaction_RewritesTheFilesDeleteFilesName(t *testing.T) {
	ctx, tbl, cat := localTable(t, iceberg.Properties{
		table.ParquetRowGroupLimitKey: "2", table.ReadSplitTargetSizeKey: "1"})
	tbl = appendRun(t, ctx, tbl, []int64{1, 2, 3, 4}, []int32{10, 20, 30, 40})
	first := addedFile(t, ctx, tbl)
	tbl = appendRun(t, ctx, tbl, []int64{5, 6, 7, 8}, []int32{50, 60, 70, 80})
	second := addedFile(t, ctx, tbl, first)
	tbl = appendRun(t, ctx, tbl, []int64{9, 10, 11, 12}, []int32{90, 100, 110, 120})
	tbl = commitDeleteFile(t, ctx, tbl, first, 1)
	tbl = commitDeleteFile(t, ctx, tbl, second, 0)
	tasks := planFiles(t, ctx, tbl)
	if len(tasks) != 6 || slices.ContainsFunc(tasks, func(task table.FileScanTask) bool { return len(task.DeleteFiles) != 2 }) {
		t.Fatalf("setup: %d scan tasks, want six with both delete files attached to each", len(tasks))
	}

	plan, rows := compact(t, ctx, cat, 128<<20)

	if len(plan.groups) != 1 || len(plan.groups[0].Tasks) != 2 ||
		slices.ContainsFunc(plan.groups[0].Tasks, func(task table.FileScanTask) bool {
			return task.File.FilePath() != first && task.File.FilePath() != second
		}) {
		t.Errorf("groups = %v, want the first two files in one group", plan.groups)
	}
	if want := []int32{10, 30, 40, 60, 70, 80, 90, 100, 110, 120}; !slices.Equal(rows, want) {
		t.Errorf("rows after the rewrite = %v, want %v", rows, want)
	}
}

// One file at the target size and five small ones, with a delete file for the
// first row of the large file and another for the row of one small file. The
// size planner bin-packs the small files and leaves the large one out, so it is
// rewritten in a group of its own. Each file is in one group, and each delete
// file, which both groups list, is dropped once.
func TestCompaction_DropsADeleteFileTwoGroupsListOnce(t *testing.T) {
	ctx, tbl, cat := localTable(t, nil)
	const large = 5000
	ids, lists := make([]int64, large), make([]int32, large)
	for i := range ids {
		ids[i], lists[i] = int64(i), int32(i)
	}
	tbl = appendRun(t, ctx, tbl, ids, lists)
	big := planFiles(t, ctx, tbl)[0].File
	tbl = appendRun(t, ctx, tbl, []int64{large}, []int32{large})
	small := addedFile(t, ctx, tbl, big.FilePath())
	for i := int32(large + 1); i < large+5; i++ {
		tbl = appendRun(t, ctx, tbl, []int64{int64(i)}, []int32{i})
	}
	tbl = commitDeleteFile(t, ctx, tbl, big.FilePath(), 0)
	commitDeleteFile(t, ctx, tbl, small, 0)

	plan, rows := compact(t, ctx, cat, big.FileSizeBytes())

	if len(plan.groups) != 2 {
		t.Errorf("%d groups, want the five small files in one and the large file in another", len(plan.groups))
	}
	var want []int32
	for i := int32(1); i < large+5; i++ {
		if i != large {
			want = append(want, i)
		}
	}
	if !slices.Equal(rows, want) {
		t.Errorf("%d rows after the rewrite, want %d: 1 to %d without %d", len(rows), len(want), large+4, large)
	}
}

// PlanFiles returns a file larger than read.split.target-size as one scan task
// per run of row groups. One file of 1,000 rows in two or more tasks and four
// files of one row are compacted at a target that fits the large file once with
// the small files, and at one that fits every task of it with them. The plan
// lists each file once, and the table keeps every row.
func TestCompaction_KeepsEveryRowOfASplitFile(t *testing.T) {
	for _, tc := range []struct {
		name   string
		target func(large, small int64, tasks int) int64
	}{
		{"target fits the file once", func(large, small int64, _ int) int64 { return large + small }},
		{"target fits every task of the file", func(large, small int64, tasks int) int64 {
			return int64(tasks)*large + small
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, tbl, cat := localTable(t, iceberg.Properties{
				table.ParquetRowGroupLimitKey: "100", table.ReadSplitTargetSizeKey: "4096"})
			const rows = 1004
			ids, lists := make([]int64, rows), make([]int32, rows)
			for i := range ids {
				ids[i], lists[i] = int64(i), int32(i)
			}
			tbl = appendRun(t, ctx, tbl, ids[:rows-4], lists[:rows-4])
			split := planFiles(t, ctx, tbl)
			large := split[0].File.FileSizeBytes()
			for i := rows - 4; i < rows; i++ {
				tbl = appendRun(t, ctx, tbl, ids[i:i+1], lists[i:i+1])
			}
			files := []string{split[0].File.FilePath()}
			var small int64
			for _, task := range planFiles(t, ctx, tbl) {
				if task.File.FilePath() != files[0] {
					files = append(files, task.File.FilePath())
					small += task.File.FileSizeBytes()
				}
			}
			target := tc.target(large, small, len(split))
			if len(split) < 2 || 4*large >= 3*target {
				t.Fatalf("setup: the large file is %d scan tasks of %d bytes at target %d, want two or more below 3/4 of it",
					len(split), large, target)
			}

			plan, got := compact(t, ctx, cat, target)

			var planned []string
			for _, g := range plan.groups {
				for _, task := range g.Tasks {
					planned = append(planned, task.File.FilePath())
				}
			}
			slices.Sort(planned)
			slices.Sort(files)
			if !slices.Equal(planned, files) {
				t.Errorf("planned %v, want each of the five data files once", planned)
			}
			if !slices.Equal(got, lists) {
				t.Errorf("%d rows after the rewrite, want %d", len(got), rows)
			}
		})
	}
}

// A sorted table's partition is not rewritten for one deleted row of a hundred:
// the file that the delete file names stays, and so does the delete file.
func TestCompaction_SortedTableLeavesAFewDeletedRows(t *testing.T) {
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	ids, lists := make([]int64, 100), make([]int32, 100)
	for i := range ids {
		ids[i], lists[i] = int64(i), int32(i)
	}
	tbl = appendRun(t, ctx, tbl, ids, lists)
	commitDeleteFile(t, ctx, tbl, planFiles(t, ctx, tbl)[0].File.FilePath(), 0)

	_, plan, err := planCompaction(ctx, cat, "ns", "t", 128<<20)
	if err != nil {
		t.Fatalf("plan: %v", err)
	}
	if len(plan.groups) != 0 || len(plan.keep) != 1 {
		t.Errorf("%d groups, %d delete files kept, want no group and the delete file kept", len(plan.groups), len(plan.keep))
	}
}

// A freshly trained partition: vector_train rewrites every row of a file with no
// cluster into a new file and deletes the old rows. The deleted rows reach half
// the partition, so the partition is rewritten whole, and the old file and its
// delete file go. The bands are sized by the undeleted data, so at a target of
// the new file's size the rewrite is one band.
func TestCompaction_SortedTableRewritesAPartitionOfDeletedRows(t *testing.T) {
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	ids, unassigned, lists, pos := make([]int64, 40), make([]int32, 40), make([]int32, 40), make([]int64, 40)
	for i := range ids {
		ids[i], unassigned[i], lists[i], pos[i] = int64(i), -1, int32(i), int64(i)
	}
	tbl = appendRun(t, ctx, tbl, ids, unassigned)
	old := addedFile(t, ctx, tbl)
	tbl = appendRun(t, ctx, tbl, ids, lists)
	tbl = commitDeleteFile(t, ctx, tbl, old, pos...)
	g := groupsFor(t, ctx, tbl)[0]
	field, _ := tbl.Schema().FindFieldByName("list")
	var target int64
	for _, task := range g.Tasks {
		if task.File.FilePath() != old {
			target = task.File.FileSizeBytes()
		}
	}
	if got := len(bands(g, field, target)); got != 1 {
		t.Errorf("%d bands for one target of undeleted data, want 1", got)
	}

	plan, rows := compact(t, ctx, cat, target)

	if len(plan.groups) != 1 || len(plan.groups[0].Tasks) != 2 {
		t.Errorf("groups = %v, want both files in one group", plan.groups)
	}
	if !slices.Equal(rows, lists) {
		t.Errorf("rows after the rewrite = %v, want %v", rows, lists)
	}
}

// orderedPartition appends four files of 4,000 rows whose list ranges are 0-9,
// 10-19, 20-29 and 30-39, one ordered run as a rewrite leaves a partition, and
// returns a target of 4/3 of the smallest file's size, at which the size
// planner finds none of them small.
func orderedPartition(t *testing.T, ctx context.Context, tbl *table.Table) (*table.Table, int64) {
	t.Helper()
	for run := range 4 {
		ids, lists := make([]int64, 4000), make([]int32, 4000)
		for i := range ids {
			ids[i], lists[i] = int64(run*4000+i), int32(run*10+i/400)
		}
		tbl = appendRun(t, ctx, tbl, ids, lists)
	}
	var sizes []int64
	for _, task := range planFiles(t, ctx, tbl) {
		sizes = append(sizes, task.File.FileSizeBytes())
	}
	return tbl, slices.Min(sizes) * 4 / 3
}

// A partition is rewritten whole once the data outside its longest ordered run
// reaches half the partition when that is below the target, and otherwise the
// target or a tenth of the partition, whichever is larger. Each case is an
// ordered run of files of one target each, or of one smaller file, holding ten
// keys apiece, and one file that spans every key, out of order with all of them.
func TestRewriteWhole(t *testing.T) {
	const target = 100
	field := iceberg.NestedField{ID: 2, Name: "list", Type: iceberg.PrimitiveTypes.Int32}
	task := func(n int, lo, hi int32, size int64) table.FileScanTask {
		b, err := iceberg.NewDataFileBuilder(*iceberg.UnpartitionedSpec, iceberg.EntryContentData,
			fmt.Sprintf("s3://b/t/data/%d.parquet", n), iceberg.ParquetFile, nil, nil, nil, 10, size)
		if err != nil {
			t.Fatal(err)
		}
		b.LowerBoundValues(map[int][]byte{2: binary.LittleEndian.AppendUint32(nil, uint32(lo))}).
			UpperBoundValues(map[int][]byte{2: binary.LittleEndian.AppendUint32(nil, uint32(hi))})
		return table.FileScanTask{File: b.Build()}
	}
	for _, tc := range []struct {
		name         string
		ordered      int   // the bytes of the ordered run
		outOfOrder   int64 // the bytes of the file that spans every key
		rewriteWhole bool
	}{
		{"half of a partition below twice the target", 60, 60, true},
		{"less than half of a partition below twice the target", 60, 50, false},
		{"the target in a partition of four targets", 300, 100, true},
		{"less than the target in a partition of four targets", 300, 90, false},
		{"a tenth of a partition of twenty targets", 1800, 200, true},
		{"one and a half targets in a partition of twenty targets", 1800, 150, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var g table.CompactionTaskGroup
			files := max(tc.ordered/target, 1)
			for i := range files {
				g.Tasks = append(g.Tasks, task(i, int32(i*10), int32(i*10+9), int64(tc.ordered/files)))
			}
			g.Tasks = append(g.Tasks, task(files, 0, int32(files*10-1), tc.outOfOrder))
			if got := rewriteWhole(g, field, target); got != tc.rewriteWhole {
				t.Errorf("rewriteWhole = %v, want %v", got, tc.rewriteWhole)
			}
		})
	}
}

// A partition of a sorted table smaller than ten targets is rewritten whole
// once the data outside its longest ordered run reaches the target size or half
// the partition (see TestRewriteWhole). Below
// that, files that span every list value wait, and five small ones are packed
// together, as on a table without a sort key.
func TestCompaction_SortedTableRewritesAPartitionOnceEnoughIsOutOfOrder(t *testing.T) {
	for _, tc := range []struct {
		name        string
		rows, files int // the files that span every list value, and the rows of each
		want        int // the files of the plan's one group, or 0 for no group
		whole       int // the partitions the plan rewrites whole
	}{
		{"two small files wait", 40, 2, 0, 0},
		{"five small files are packed together", 40, 5, 5, 0},
		{"two large files rewrite the partition", 4000, 2, 6, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
			tbl, target := orderedPartition(t, ctx, tbl)
			ids, lists := make([]int64, tc.rows), make([]int32, tc.rows)
			for f := range tc.files {
				for i := range ids {
					ids[i], lists[i] = int64(100_000+f*tc.rows+i), int32(i%40)
				}
				tbl = appendRun(t, ctx, tbl, ids, lists)
			}
			var sizes []int64
			for _, task := range planFiles(t, ctx, tbl) {
				sizes = append(sizes, task.File.FileSizeBytes())
			}
			if small := slices.Min(sizes); tc.rows == 40 && 5*small >= target {
				t.Fatalf("five small files of %d bytes reach the %d-byte target", small, target)
			}

			_, plan, err := planCompaction(ctx, cat, "ns", "t", target)
			if err != nil {
				t.Fatalf("plan: %v", err)
			}
			if plan.whole != tc.whole {
				t.Errorf("the plan rewrites %d partitions whole, want %d", plan.whole, tc.whole)
			}
			if tc.want == 0 {
				if len(plan.groups) != 0 {
					t.Errorf("groups = %v, want none", plan.groups)
				}
				return
			}
			if len(plan.groups) != 1 || len(plan.groups[0].Tasks) != tc.want {
				t.Fatalf("groups = %v, want one group of %d files", plan.groups, tc.want)
			}
			_, rows := compact(t, ctx, cat, target)
			if want := 16000 + tc.rows*tc.files; len(rows) != want {
				t.Errorf("%d rows after the rewrite, want %d", len(rows), want)
			}
			_, again, err := planCompaction(ctx, cat, "ns", "t", target)
			if err != nil {
				t.Fatalf("plan: %v", err)
			}
			if len(again.groups) != 0 {
				t.Errorf("%d groups in the next plan, want none", len(again.groups))
			}
		})
	}
}

// A NULL partition value and the string "<nil>" are two partitions.
func TestPartitionKey(t *testing.T) {
	byLabel := iceberg.NewPartitionSpec(iceberg.PartitionField{SourceIDs: []int{3}, FieldID: 1000,
		Name: "label", Transform: iceberg.IdentityTransform{}})
	key := func(label any) string {
		return partitionKey(dataFile(t, byLabel, "s3://b/t/data/a.parquet", map[int]any{1000: label}))
	}
	if key(nil) == key("<nil>") {
		t.Errorf("a NULL partition and the string \"<nil>\" share the key %q", key(nil))
	}
}

// A group larger than the target file size is read by one worker, and a group
// within the target by iceberg-go's default number.
func TestReadWorkers(t *testing.T) {
	const target = 128 << 20
	if got := readWorkers(table.CompactionTaskGroup{TotalSizeBytes: target + 1}, target); got != 1 {
		t.Errorf("a group over the target is read by %d workers, want 1", got)
	}
	if got := readWorkers(table.CompactionTaskGroup{TotalSizeBytes: target}, target); got != 0 {
		t.Errorf("a group within the target is read by %d workers, want 0, iceberg-go's default", got)
	}
}

// A plan's target is --target-size-mb when given, else the table's
// write.target-file-size-bytes, else 512 MiB, and the plan names which.
func TestPlanCompaction_TargetIsTheTablesUnlessGiven(t *testing.T) {
	own := iceberg.Properties{table.WriteTargetFileSizeBytesKey: "4096"}
	for _, tc := range []struct {
		name        string
		props       iceberg.Properties
		given, want int64
		from        string
	}{
		{"the table's property", own, 0, 4096, "write.target-file-size-bytes"},
		{"no property", nil, 0, 512 << 20, "iceberg-go's default"},
		{"given", own, 1 << 20, 1 << 20, "--target-size-mb"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, _, cat := localTable(t, tc.props)
			_, plan, err := planCompaction(ctx, cat, "ns", "t", tc.given)
			if err != nil {
				t.Fatalf("plan: %v", err)
			}
			if plan.target != tc.want || plan.targetFrom != tc.from {
				t.Errorf("target = %d from %s, want %d from %s", plan.target, plan.targetFrom, tc.want, tc.from)
			}
		})
	}
}

// The target is the size given, else the table's write.target-file-size-bytes
// when it reads as a number, else iceberg-go's 512 MiB default, each named by
// what set it.
func TestTargetOf(t *testing.T) {
	for _, tc := range []struct {
		name  string
		given int64
		props iceberg.Properties
		want  int64
		from  string
	}{
		{"given", 1 << 20, iceberg.Properties{table.WriteTargetFileSizeBytesKey: "4096"}, 1 << 20, "--target-size-mb"},
		{"the table's property", 0, iceberg.Properties{table.WriteTargetFileSizeBytesKey: "4096"}, 4096, "write.target-file-size-bytes"},
		{"a property that is not a number", 0, iceberg.Properties{table.WriteTargetFileSizeBytesKey: "4k"}, 512 << 20, "iceberg-go's default"},
		{"no property", 0, nil, 512 << 20, "iceberg-go's default"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got, from := targetOf(tc.given, tc.props); got != tc.want || from != tc.from {
				t.Errorf("targetOf = %d from %s, want %d from %s", got, from, tc.want, tc.from)
			}
		})
	}
}

// A sorted partition whose files overlap and carry a position-delete file is
// rewritten band by band with the deleted row left out, and the delete file is
// dropped. Every row has its own list value, the first file's even and the
// second's odd, so the rows left show which file the delete applied to.
func TestCompaction_SortedRewriteAppliesDeletes(t *testing.T) {
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	ids, lists := make([]int64, 40), make([]int32, 40)
	for i := range ids {
		ids[i], lists[i] = int64(i), int32(i%20*2+i/20)
	}
	tbl = appendRun(t, ctx, tbl, ids[:20], lists[:20])
	first := addedFile(t, ctx, tbl)
	tbl = appendRun(t, ctx, tbl, ids[20:], lists[20:])
	target := planFiles(t, ctx, tbl)[0].File.FileSizeBytes()
	commitDeleteFile(t, ctx, tbl, first, 3)

	_, rows := compact(t, ctx, cat, target)

	want := slices.Delete(slices.Clone(lists), 3, 4)
	slices.Sort(want)
	if !slices.Equal(rows, want) {
		t.Errorf("rows after the rewrite = %v, want %v", rows, want)
	}
}
