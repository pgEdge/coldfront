package main

import (
	"cmp"
	"context"
	"encoding/binary"
	"maps"
	"slices"
	"sync"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/catalog"
	"github.com/apache/iceberg-go/catalog/hadoop"
	iceio "github.com/apache/iceberg-go/io"
	"github.com/apache/iceberg-go/table"
)

// mergeSchema is the smallest table that can show the difference between a merge
// and an append: a sort column, and a payload column to prove rows travel with it.
func mergeSchema() *iceberg.Schema {
	return iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64, Required: true},
		iceberg.NestedField{ID: 2, Name: "list", Type: iceberg.PrimitiveTypes.Int32},
	)
}

// localTable creates a real Iceberg table on disk through the filesystem catalog,
// so the merge under test runs against the same read, write and commit paths it
// uses in production rather than against a stub. Filesystem rather than a SQL
// catalog because the sqlite driver would add nineteen modules, one of them CGO,
// to a module whose whole point is to quarantine heavy dependencies.
func localTable(t *testing.T, props iceberg.Properties, opts ...catalog.CreateTableOpt) (context.Context, *table.Table, catalog.Catalog) {
	t.Helper()
	ctx := context.Background()
	cat, err := hadoop.NewCatalog(ctx, "test", "file://"+t.TempDir(), nil)
	if err != nil {
		t.Fatalf("load catalog: %v", err)
	}
	if err := cat.CreateNamespace(ctx, catalog.ToIdentifier("ns"), nil); err != nil {
		t.Fatalf("create namespace: %v", err)
	}
	tbl, err := cat.CreateTable(ctx, catalog.ToIdentifier("ns", "t"), mergeSchema(),
		append([]catalog.CreateTableOpt{catalog.WithProperties(props)}, opts...)...)
	if err != nil {
		t.Fatalf("create table: %v", err)
	}
	return ctx, tbl, cat
}

// appendRun commits one data file holding the given rows, in the order given. A
// negative list value stands for NULL, which is what an unassigned row carries.
func appendRun(t *testing.T, ctx context.Context, tbl *table.Table, ids []int64, lists []int32) *table.Table {
	t.Helper()
	arrowSchema, err := table.SchemaToArrowSchema(tbl.Schema(), nil, true, false)
	if err != nil {
		t.Fatalf("arrow schema: %v", err)
	}
	bld := array.NewRecordBuilder(memory.DefaultAllocator, arrowSchema)
	defer bld.Release()
	for i := range ids {
		bld.Field(0).(*array.Int64Builder).Append(ids[i])
		if lists[i] < 0 {
			bld.Field(1).(*array.Int32Builder).AppendNull()
		} else {
			bld.Field(1).(*array.Int32Builder).Append(lists[i])
		}
	}
	rec := bld.NewRecordBatch()
	defer rec.Release()

	at := array.NewTableFromRecords(arrowSchema, []arrow.RecordBatch{rec})
	defer at.Release()

	txn := tbl.NewTransaction()
	if err := txn.AppendTable(ctx, at, int64(len(ids)), nil); err != nil {
		t.Fatalf("append run: %v", err)
	}
	out, err := txn.Commit(ctx)
	if err != nil {
		t.Fatalf("commit run: %v", err)
	}
	return out
}

// readColumn returns the table's list column in the order the scan yields it,
// with NULL rendered as -1 so one slice can express both.
func readColumn(t *testing.T, ctx context.Context, tbl *table.Table) []int32 {
	t.Helper()
	at, err := tbl.Scan().ToArrowTable(ctx)
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	defer at.Release()

	var got []int32
	col := at.Column(1).Data()
	for _, chunk := range col.Chunks() {
		vals := chunk.(*array.Int32)
		for i := 0; i < vals.Len(); i++ {
			if vals.IsNull(i) {
				got = append(got, -1)
				continue
			}
			got = append(got, vals.Value(i))
		}
	}
	return got
}

// groupsFor bin-packs every file in the current snapshot into one group, which is
// what the planner produces for a table of small files.
func groupsFor(t *testing.T, ctx context.Context, tbl *table.Table) []table.CompactionTaskGroup {
	t.Helper()
	tasks, err := tbl.Scan().PlanFiles(ctx)
	if err != nil {
		t.Fatalf("plan files: %v", err)
	}
	var total int64
	for _, task := range tasks {
		total += task.File.FileSizeBytes()
	}
	return []table.CompactionTaskGroup{{Tasks: tasks, TotalSizeBytes: total}}
}

func TestRewriteSorted_MergesOverlappingRuns(t *testing.T) {
	// Two files, each already sorted, whose ranges interleave. This is what a
	// clustered table accumulates: every batch cold write orders its own rows, so
	// each new file spans the whole of key space. Appending them in file order
	// would yield 0,5,10,1,6,11 and leave a probe reading both halves; only a merge
	// on the column produces one ordered run.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	tbl = appendRun(t, ctx, tbl, []int64{1, 2, 3}, []int32{0, 5, 10})
	tbl = appendRun(t, ctx, tbl, []int64{4, 5, 6}, []int32{1, 6, 11})

	field, ok := tbl.Schema().FindFieldByName("list")
	if !ok {
		t.Fatal("sort column missing from schema")
	}
	if _, err := rewrite(ctx, tbl, &planResult{groups: groupsFor(t, ctx, tbl), sorted: true, sortKey: field, target: 128 << 20}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}

	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	want := []int32{0, 1, 5, 6, 10, 11}
	got := readColumn(t, ctx, merged)
	if len(got) != len(want) {
		t.Fatalf("row count = %d, want %d (%v)", len(got), len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("merged order = %v, want %v", got, want)
		}
	}
}

func TestRewriteSorted_UnassignedRowsSortLast(t *testing.T) {
	// A row another engine appended carries no assignment. Keeping those rows
	// together at the end is what lets a probe read them in proportion to their own
	// size rather than meeting them in every row group.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	tbl = appendRun(t, ctx, tbl, []int64{1, 2}, []int32{-1, 7})
	tbl = appendRun(t, ctx, tbl, []int64{3, 4}, []int32{2, -1})

	field, _ := tbl.Schema().FindFieldByName("list")
	if _, err := rewrite(ctx, tbl, &planResult{groups: groupsFor(t, ctx, tbl), sorted: true, sortKey: field, target: 128 << 20}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	got := readColumn(t, ctx, merged)
	want := []int32{2, 7, -1, -1}
	if len(got) != len(want) {
		t.Fatalf("row count = %d, want %d (%v)", len(got), len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("merged order = %v, want %v (-1 is NULL)", got, want)
		}
	}
}

func TestRewriteSorted_PreservesRowsWithNoSortableOrder(t *testing.T) {
	// One file, already ordered: the merge must be a no-op on content. This is the
	// idempotence a second compaction pass depends on.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	tbl = appendRun(t, ctx, tbl, []int64{1, 2, 3}, []int32{4, 8, 12})

	field, _ := tbl.Schema().FindFieldByName("list")
	if _, err := rewrite(ctx, tbl, &planResult{groups: groupsFor(t, ctx, tbl), sorted: true, sortKey: field, target: 128 << 20}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	got := readColumn(t, ctx, merged)
	want := []int32{4, 8, 12}
	if len(got) != len(want) {
		t.Fatalf("row count = %d, want %d (%v)", len(got), len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("order = %v, want %v", got, want)
		}
	}
}

func TestRewriteSorted_RowsStayIntact(t *testing.T) {
	// The sort permutes every column or none: a reorder that moved the sort column
	// alone would leave each row carrying another row's payload, which no assertion
	// on the sort column's order can see.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	tbl = appendRun(t, ctx, tbl, []int64{10, 20, 30}, []int32{0, 5, 10})
	tbl = appendRun(t, ctx, tbl, []int64{40, 50, 60}, []int32{1, 6, 11})

	field, _ := tbl.Schema().FindFieldByName("list")
	if _, err := rewrite(ctx, tbl, &planResult{groups: groupsFor(t, ctx, tbl), sorted: true, sortKey: field, target: 128 << 20}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	at, err := merged.Scan().ToArrowTable(ctx)
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	defer at.Release()

	// Each id is paired with exactly one list value, so the pairing itself is
	// asserted, not a formula over the ids.
	want := map[int32]int64{0: 10, 5: 20, 10: 30, 1: 40, 6: 50, 11: 60}
	ids := at.Column(0).Data()
	lists := at.Column(1).Data()
	var n int
	for c := range ids.Chunks() {
		idv := ids.Chunk(c).(*array.Int64)
		lsv := lists.Chunk(c).(*array.Int32)
		for i := 0; i < idv.Len(); i++ {
			if got := idv.Value(i); got != want[lsv.Value(i)] {
				t.Errorf("list %d carries id %d, want %d", lsv.Value(i), got, want[lsv.Value(i)])
			}
			n++
		}
	}
	if n != len(want) {
		t.Fatalf("read %d rows, want %d", n, len(want))
	}
}

func TestRewriteSorted_WritesTheBandsInKeyOrder(t *testing.T) {
	// Two runs that each span every key, as batch cold writes leave a clustered
	// table, rewritten at a target of a quarter of their size, so in four bands.
	// The rows reach the writer one band at a time, in key order, and each band
	// here is smaller than sortRows, so it arrives as one batch. The writer cuts
	// files at the target across bands, the files cover disjoint key ranges in
	// order, and every row keeps its payload. Row groups of ten rows let the
	// writer measure what it has written at this scale.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list", table.ParquetRowGroupLimitKey: "10"})
	want := map[int64]int32{}
	for run := range 2 {
		var ids []int64
		var lists []int32
		for list := range int32(40) {
			for i := range 10 {
				id := int64(run*400 + int(list)*10 + i)
				ids, lists = append(ids, id), append(lists, list)
				want[id] = list
			}
		}
		tbl = appendRun(t, ctx, tbl, ids, lists)
	}
	groups := groupsFor(t, ctx, tbl)
	field, _ := tbl.Schema().FindFieldByName("list")
	target := (groups[0].TotalSizeBytes + 3) / 4

	var batches [][2]int32
	for rec, err := range sortedBands(ctx, tbl, groups[0].Tasks, bands(groups[0], field, target), field) {
		if err != nil {
			t.Fatalf("read bands: %v", err)
		}
		if lists := rec.Column(1).(*array.Int32); lists.Len() > 0 {
			if !slices.IsSorted(lists.Int32Values()) {
				t.Errorf("a batch is out of key order: %v", lists.Int32Values())
			}
			batches = append(batches, [2]int32{lists.Value(0), lists.Value(lists.Len() - 1)})
		}
		rec.Release()
	}
	if want := [][2]int32{{0, 9}, {10, 19}, {20, 29}, {30, 39}}; !slices.Equal(batches, want) {
		t.Errorf("batches spanning %v, want one per band, %v", batches, want)
	}

	if _, err := rewrite(ctx, tbl, &planResult{groups: groups, sorted: true, sortKey: field, target: target}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}

	tasks, err := merged.Scan().PlanFiles(ctx)
	if err != nil {
		t.Fatalf("plan files: %v", err)
	}
	var ranges [][2]int32
	for _, task := range tasks {
		lower, upper := task.File.LowerBoundValues()[field.ID], task.File.UpperBoundValues()[field.ID]
		ranges = append(ranges, [2]int32{int32(binary.LittleEndian.Uint32(lower)), int32(binary.LittleEndian.Uint32(upper))})
	}
	slices.SortFunc(ranges, func(a, b [2]int32) int { return cmp.Compare(a[0], b[0]) })
	if len(ranges) < 2 {
		t.Fatalf("file key ranges after the rewrite = %v, want the files cut at the target", ranges)
	}
	for i := 1; i < len(ranges); i++ {
		if ranges[i][0] < ranges[i-1][1] {
			t.Fatalf("file key ranges overlap: %v", ranges)
		}
	}

	at, err := merged.Scan().ToArrowTable(ctx)
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	defer at.Release()
	got := map[int64]int32{}
	for c := range at.Column(0).Data().Chunks() {
		ids := at.Column(0).Data().Chunk(c).(*array.Int64)
		lists := at.Column(1).Data().Chunk(c).(*array.Int32)
		for i := range ids.Len() {
			if lists.IsNull(i) {
				t.Fatalf("row %d lost its list value", ids.Value(i))
			}
			got[ids.Value(i)] = lists.Value(i)
		}
	}
	if int(at.NumRows()) != len(want) || !maps.Equal(got, want) {
		t.Fatalf("%d rows after the rewrite with %d distinct ids, want each of the %d rows once with its list",
			at.NumRows(), len(got), len(want))
	}
}

// countingIO counts the opens of each file through the IO it wraps.
type countingIO struct {
	iceio.WriteFileIO
	mu    sync.Mutex
	opens map[string]int
}

func (c *countingIO) Open(ctx context.Context, name string) (iceio.File, error) {
	c.mu.Lock()
	c.opens[name]++
	c.mu.Unlock()
	return c.WriteFileIO.Open(ctx, name)
}

func TestRewriteBands_OpensAFileOnlyForTheBandsItsKeysCanFallIn(t *testing.T) {
	// A partition rewritten in four bands of ten keys: four files that each hold
	// one band, as an ordered partition does, a file whose keys are all NULL, a
	// file with a key in the second band and a NULL key, a file whose highest
	// key is the first key of the third band, and a file written without key
	// bounds, which could hold keys of any band. Every open is a
	// request to the object store, so a band opens only the files that can hold
	// its keys, and the read of the NULL keys only the files that record one.
	ctx, tbl, _ := localTable(t, iceberg.Properties{sortKeyProp: "list"})
	want := map[int64]int{} // a file's lowest id: the opens it needs
	for band := range int32(4) {
		var ids []int64
		var lists []int32
		for list := band * 10; list < band*10+10; list++ {
			ids, lists = append(ids, int64(list)), append(lists, list)
		}
		tbl = appendRun(t, ctx, tbl, ids, lists)
		want[int64(band*10)] = 1
	}
	tbl = appendRun(t, ctx, tbl, []int64{100, 101}, []int32{-1, -1})
	want[100] = 1
	tbl = appendRun(t, ctx, tbl, []int64{102, 103}, []int32{15, -1})
	want[102] = 2
	tbl = appendRun(t, ctx, tbl, []int64{104, 105}, []int32{12, 20})
	want[104] = 2
	txn := tbl.NewTransaction()
	if err := txn.SetProperties(iceberg.Properties{table.MetricsModeColumnConfPrefix + ".list": "counts"}); err != nil {
		t.Fatalf("set metrics mode: %v", err)
	}
	tbl, err := txn.Commit(ctx)
	if err != nil {
		t.Fatalf("commit metrics mode: %v", err)
	}
	tbl = appendRun(t, ctx, tbl, []int64{200, 201}, []int32{25, 34})
	want[200] = 4

	groups := groupsFor(t, ctx, tbl)
	field, _ := tbl.Schema().FindFieldByName("list")
	fsys, err := tbl.FS(ctx)
	if err != nil {
		t.Fatalf("table IO: %v", err)
	}
	counter := &countingIO{WriteFileIO: fsys.(iceio.WriteFileIO), opens: map[string]int{}}
	counted := table.New(tbl.Identifier(), tbl.Metadata(), tbl.MetadataLocation(),
		func(context.Context) (iceio.IO, error) { return counter, nil }, nil)

	res, err := rewriteBands(ctx, counted, groups[0], field, (groups[0].TotalSizeBytes+3)/4)
	if err != nil {
		t.Fatalf("rewrite bands: %v", err)
	}
	var rows int64
	for _, f := range res.NewDataFiles {
		rows += f.Count()
	}
	if rows != 48 {
		t.Errorf("the rewrite wrote %d rows, want all 48", rows)
	}
	for _, task := range groups[0].Tasks {
		lowest := int64(binary.LittleEndian.Uint64(task.File.LowerBoundValues()[1]))
		if got := counter.opens[task.File.FilePath()]; got != want[lowest] {
			t.Errorf("the file with ids from %d was opened %d times, want %d", lowest, got, want[lowest])
		}
	}
}

func TestRewriteSorted_ReadsPagesAboveTheReaderLimit(t *testing.T) {
	// DuckDB writes a vector column's pages larger than the Parquet reader's
	// default limits. The table here limits pages to 64 bytes, far below the
	// pages its own files hold, and the rewrite still reads every row.
	ctx, tbl, cat := localTable(t, iceberg.Properties{sortKeyProp: "list",
		table.ParquetMaxCompressedPageSizeBytesKey: "64", table.ParquetMaxUncompressedPageSizeBytesKey: "64"})
	ids, lists := make([]int64, 200), make([]int32, 200)
	for i := range ids {
		ids[i], lists[i] = int64(i), int32(i%20)
	}
	tbl = appendRun(t, ctx, tbl, ids, lists)

	field, _ := tbl.Schema().FindFieldByName("list")
	if _, err := rewrite(ctx, tbl, &planResult{groups: groupsFor(t, ctx, tbl), sorted: true, sortKey: field,
		target: 128 << 20}); err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	merged, err := cat.LoadTable(ctx, catalog.ToIdentifier("ns", "t"))
	if err != nil {
		t.Fatalf("reload: %v", err)
	}
	at, err := merged.Scan(table.WithOptions(iceberg.Properties{
		table.ParquetMaxCompressedPageSizeBytesKey: "1048576", table.ParquetMaxUncompressedPageSizeBytesKey: "1048576"})).ToArrowTable(ctx)
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	defer at.Release()
	if at.NumRows() != 200 {
		t.Fatalf("%d rows after the rewrite, want 200", at.NumRows())
	}
}
