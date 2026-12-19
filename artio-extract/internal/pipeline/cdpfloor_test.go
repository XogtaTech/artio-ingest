package pipeline

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/schema"
)

// The files the extract lands must be ones the readers of Cloudera CDP 7.1.9
// accept: Parquet 1.10 (Hive), Impala 4.0's own reader, and Iceberg 1.3.
// tests/cdp-compat proves the reading against those engines; this holds the
// encoding it depends on, so a writer default that moves fails here first.
func TestALandedFileIsOneCDPReads(t *testing.T) {
	sc := arrow.NewSchema([]arrow.Field{
		{Name: "small", Type: arrow.PrimitiveTypes.Int16, Nullable: true},
		{Name: "day", Type: arrow.FixedWidthTypes.Date32, Nullable: true},
		{Name: "at", Type: &arrow.TimestampType{Unit: arrow.Microsecond, TimeZone: "UTC"}, Nullable: true},
		{Name: "amount", Type: &arrow.Decimal128Type{Precision: 9, Scale: 2}, Nullable: true},
		{Name: "name", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, sc)
	defer b.Release()
	b.Field(0).(*array.Int16Builder).Append(-32768)
	b.Field(1).(*array.Date32Builder).Append(20805)
	b.Field(2).(*array.TimestampBuilder).Append(1797600000000000)
	b.Field(3).AppendNull()
	b.Field(4).(*array.StringBuilder).Append("Zoë")
	rec := b.NewRecord()
	defer rec.Release()

	path := filepath.Join(t.TempDir(), "f.parquet")
	w, err := NewParquetWriter(path, sc)
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	r, err := file.NewParquetReader(f)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	md := r.MetaData()
	if v := md.Version(); v != parquet.V1_0 {
		t.Errorf("footer format version %v; Impala 4.0 reads only 1.0", v)
	}
	rg := md.RowGroup(0)
	for i := 0; i < rg.NumColumns(); i++ {
		cc, err := rg.ColumnChunk(i)
		if err != nil {
			t.Fatal(err)
		}
		if cc.Compression() != compress.Codecs.Snappy {
			t.Errorf("column %d is %v, want SNAPPY", i, cc.Compression())
		}
	}
	// The width and the time unit survive as annotations a Parquet 1.10
	// reader understands (converted types), not only as logical types.
	want := map[string]schema.ConvertedType{
		"small": schema.ConvertedTypes.Int16, "day": schema.ConvertedTypes.Date,
		"at": schema.ConvertedTypes.TimestampMicros, "amount": schema.ConvertedTypes.Decimal,
		"name": schema.ConvertedTypes.UTF8,
	}
	for i := 0; i < md.Schema.NumColumns(); i++ {
		col := md.Schema.Column(i)
		if got := col.ConvertedType(); got != want[col.Name()] {
			t.Errorf("%s: converted type %v, want %v", col.Name(), got, want[col.Name()])
		}
	}
}
