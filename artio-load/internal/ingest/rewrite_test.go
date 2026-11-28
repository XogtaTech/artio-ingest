package ingest

import (
	"bytes"
	"context"
	"strconv"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// The merge rewrite had no tests. It was rewritten to stream by record batch
// instead of materialising the whole file twice, so these pin both the
// behaviour and the property that motivated the change — that a file larger
// than one batch is handled a batch at a time and still comes out right.

// buildParquet writes rows [start, start+n) as a single row group.
func buildParquet(t *testing.T, start, n int64) []byte {
	return buildParquetRowGroups(t, start, n, n)
}

// buildParquetRowGroups writes the same rows split across row groups of
// perGroup rows.
//
// The distinction turns out to matter more than it looks. A Parquet reader
// cannot hand out less than a row group, so a file written as one enormous row
// group is decoded whole however small the batch size — and streaming buys
// nothing. Files written by Spark and by this platform have many row groups,
// which is the shape a rewrite should be measured against.
func buildParquetRowGroups(t *testing.T, start, n, perGroup int64) []byte {
	t.Helper()
	mem := memory.NewGoAllocator()
	schema := arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.PrimitiveTypes.Int64},
		{Name: "region", Type: arrow.BinaryTypes.String},
		{Name: "payload", Type: arrow.BinaryTypes.String},
	}, nil)

	var buf bytes.Buffer
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, &buf, props, pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatalf("writer: %v", err)
	}
	for begin := start; begin < start+n; begin += perGroup {
		end := begin + perGroup
		if end > start+n {
			end = start + n
		}
		b := array.NewRecordBuilder(mem, schema)
		for i := begin; i < end; i++ {
			b.Field(0).(*array.Int64Builder).Append(i)
			b.Field(1).(*array.StringBuilder).Append("r" + strconv.FormatInt(i%3, 10))
			b.Field(2).(*array.StringBuilder).Append("row-" + strconv.FormatInt(i, 10))
		}
		rec := b.NewRecord()
		if err := fw.Write(rec); err != nil {
			t.Fatalf("write: %v", err)
		}
		rec.Release()
		b.Release()
	}
	if err := fw.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}
	return buf.Bytes()
}

// idsIn reads the id column back so a test can assert on exactly which rows
// survived rather than only on counts.
func idsIn(t *testing.T, data []byte) []int64 {
	t.Helper()
	pf, err := file.NewParquetReader(bytes.NewReader(data))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer pf.Close()
	fr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.NewGoAllocator())
	if err != nil {
		t.Fatalf("reader: %v", err)
	}
	tbl, err := fr.ReadTable(context.Background())
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	defer tbl.Release()

	var out []int64
	for _, chunk := range tbl.Column(0).Data().Chunks() {
		a := chunk.(*array.Int64)
		for i := 0; i < a.Len(); i++ {
			out = append(out, a.Value(i))
		}
	}
	return out
}

func keySet(cols []string, keys ...string) *KeySet {
	ks := &KeySet{KeyCols: cols, Keys: map[string]struct{}{}}
	for _, k := range keys {
		ks.Keys[k] = struct{}{}
	}
	return ks
}

func TestRewriteDropsExactlyTheSupersededRows(t *testing.T) {
	data := buildParquet(t, 1, 10)
	out, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id"}, "3", "7"))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if kept != 8 || dropped != 2 {
		t.Fatalf("kept=%d dropped=%d, want 8/2", kept, dropped)
	}
	got := idsIn(t, out)
	if len(got) != 8 {
		t.Fatalf("rewritten file has %d rows, want 8", len(got))
	}
	for _, id := range got {
		if id == 3 || id == 7 {
			t.Fatalf("superseded row %d survived", id)
		}
	}
}

func TestRewriteSpansManyRecordBatches(t *testing.T) {
	// The property the streaming rewrite exists for. The reader batches at
	// 64Ki rows, so this file is read in three passes and the rewrite has to
	// be correct across the seams — including a key in the last batch, which a
	// first-batch-only bug would silently keep.
	const n = 150_000
	data := buildParquet(t, 1, n)

	drop := []string{"1", "65536", "65537", "131072", "150000"}
	out, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id"}, drop...))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if dropped != int64(len(drop)) {
		t.Fatalf("dropped=%d, want %d", dropped, len(drop))
	}
	if kept != n-int64(len(drop)) {
		t.Fatalf("kept=%d, want %d", kept, n-int64(len(drop)))
	}

	got := idsIn(t, out)
	if int64(len(got)) != kept {
		t.Fatalf("file holds %d rows but kept=%d", len(got), kept)
	}
	gone := map[int64]bool{1: true, 65536: true, 65537: true, 131072: true, 150000: true}
	for _, id := range got {
		if gone[id] {
			t.Fatalf("superseded row %d survived across a batch boundary", id)
		}
	}
	// Row order has to be preserved: a merge that reordered rows would still
	// pass a count check and quietly change every downstream file's layout.
	for i := 1; i < len(got); i++ {
		if got[i] <= got[i-1] {
			t.Fatalf("row order broken at %d: %d then %d", i, got[i-1], got[i])
		}
	}
}

func TestPruningFalsePositiveReturnsNothing(t *testing.T) {
	// No key matched, so the caller leaves the original file in place. Anything
	// other than a nil result would replace a file for no reason and churn the
	// table's history.
	data := buildParquet(t, 1, 100)
	out, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id"}, "999999"))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if dropped != 0 || kept != 100 {
		t.Fatalf("kept=%d dropped=%d, want 100/0", kept, dropped)
	}
	if out != nil {
		t.Fatalf("returned %d bytes for an untouched file", len(out))
	}
}

func TestFullySupersededFile(t *testing.T) {
	data := buildParquet(t, 1, 5)
	out, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id"}, "1", "2", "3", "4", "5"))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if kept != 0 || dropped != 5 {
		t.Fatalf("kept=%d dropped=%d, want 0/5", kept, dropped)
	}
	if got := idsIn(t, out); len(got) != 0 {
		t.Fatalf("fully superseded file kept %d rows", len(got))
	}
}

func TestCompositeKey(t *testing.T) {
	data := buildParquet(t, 1, 12)
	// id % 3 drives region, so id=4 is r1 and id=5 is r2.
	out, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id", "region"}, "4"+keySep+"r1"))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if dropped != 1 || kept != 11 {
		t.Fatalf("kept=%d dropped=%d, want 11/1", kept, dropped)
	}
	for _, id := range idsIn(t, out) {
		if id == 4 {
			t.Fatal("composite key did not match")
		}
	}
}

func TestCompositeKeyDoesNotMatchOnOnePart(t *testing.T) {
	// id=4 with the wrong region must survive: a merge that matched on the
	// first column alone would delete rows nobody asked it to.
	data := buildParquet(t, 1, 12)
	_, kept, dropped, err := RewriteDrop(context.Background(), data,
		keySet([]string{"id", "region"}, "4"+keySep+"r2"))
	if err != nil {
		t.Fatalf("rewrite: %v", err)
	}
	if dropped != 0 || kept != 12 {
		t.Fatalf("kept=%d dropped=%d, want 12/0 — a partial key matched", kept, dropped)
	}
}

func TestMissingKeyColumnFailsBeforeReadingData(t *testing.T) {
	data := buildParquet(t, 1, 10)
	_, _, _, err := RewriteDrop(context.Background(), data,
		keySet([]string{"no_such_column"}, "1"))
	if err == nil {
		t.Fatal("a key column that is not in the file was accepted")
	}
}
