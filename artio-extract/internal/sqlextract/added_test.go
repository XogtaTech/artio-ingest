package sqlextract

import (
	"io"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

type fakeReader struct {
	schema *arrow.Schema
	recs   []arrow.Record
}

func (f *fakeReader) Schema() *arrow.Schema    { return f.schema }
func (f *fakeReader) Fields() []manifest.Field { return []manifest.Field{{Name: "id", Type: "int64"}} }
func (f *fakeReader) Close() error             { return nil }
func (f *fakeReader) Next() (arrow.Record, error) {
	if len(f.recs) == 0 {
		return nil, io.EOF
	}
	r := f.recs[0]
	f.recs = f.recs[1:]
	return r, nil
}

func TestAddedColumnsRideOnEveryRecordAndTheManifest(t *testing.T) {
	schema := arrow.NewSchema([]arrow.Field{{Name: "id", Type: arrow.PrimitiveTypes.Int64}}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, schema)
	b.Field(0).(*array.Int64Builder).AppendValues([]int64{1, 2, 3}, nil)
	rec := b.NewRecord()
	b.Release()
	r, err := withAdded(&fakeReader{schema: schema, recs: []arrow.Record{rec}}, []AddedColumn{
		{Name: "business_date", Type: "date", Value: "2026-09-01"},
		{Name: "source_system", Type: "string", Value: "kyc"},
		{Name: "run_no", Type: "long", Value: "7"},
	})
	if err != nil {
		t.Fatal(err)
	}
	if n := len(r.Schema().Fields()); n != 4 {
		t.Fatalf("schema has %d fields", n)
	}
	// The manifest keeps the source fields only: the fingerprint drift is
	// judged by must not change because a column was added.
	if f := r.Fields(); len(f) != 1 || f[0].Name != "id" {
		t.Fatalf("manifest fields: %+v", f)
	}
	out, err := r.Next()
	if err != nil {
		t.Fatal(err)
	}
	defer out.Release()
	if out.NumCols() != 4 || out.NumRows() != 3 {
		t.Fatalf("%d x %d", out.NumCols(), out.NumRows())
	}
	dates := out.Column(1).(*array.Date32)
	want := arrow.Date32FromTime(mustDate("2026-09-01"))
	for i := 0; i < 3; i++ {
		if dates.Value(i) != want {
			t.Fatalf("row %d: %v", i, dates.Value(i))
		}
	}
	if s := out.Column(2).(*array.String); s.Value(2) != "kyc" {
		t.Fatalf("%q", s.Value(2))
	}
	if l := out.Column(3).(*array.Int64); l.Value(0) != 7 {
		t.Fatalf("%d", l.Value(0))
	}
	if _, err := r.Next(); err != io.EOF {
		t.Fatalf("expected EOF, got %v", err)
	}
	// What cannot be a constant column is refused before a row is read.
	if _, err := withAdded(&fakeReader{schema: schema}, []AddedColumn{{Name: "id", Type: "string", Value: "x"}}); err == nil {
		t.Fatal("a source column's name must be refused")
	}
	if _, err := withAdded(&fakeReader{schema: schema}, []AddedColumn{{Name: "d", Type: "date", Value: "yesterday"}}); err == nil {
		t.Fatal("a non-date must be refused")
	}
	if _, err := withAdded(&fakeReader{schema: schema}, []AddedColumn{{Name: "d", Type: "decimal", Value: "1"}}); err == nil {
		t.Fatal("an unknown type must be refused")
	}
}

func mustDate(v string) time.Time {
	t, err := time.Parse("2006-01-02", v)
	if err != nil {
		panic(err)
	}
	return t
}
