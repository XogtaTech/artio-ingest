package main

import (
	"bytes"
	"context"
	"io"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/mainframeconv/config"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

type nopCloser struct{ io.Writer }

func (nopCloser) Close() error { return nil }

// A leading-P field (PIC PPP9(2) = 0.00042 for stored 42) gave the writer
// decimal(2,5), which arrow-go panicked on. Through this command's decode it
// is decimal(5,5) in the file and in the manifest's Iceberg type, with the
// value exact; trailing P (9(2)PPP = 42000) is unchanged.
func TestPScaleThroughTheExtractDecode(t *testing.T) {
	const cb = `       01  PS-REC.
           05  PS-UP     PIC 9(2)PPP.
           05  PS-DOWN   PIC PPP9(2).
           05  PS-DNS    PIC SVPPP9(3) COMP-3.
`
	// cp037 "42" "42", then -123 packed.
	data := []byte{0xF4, 0xF2, 0xF4, 0xF2, 0x12, 0x3D}
	for _, fast := range []bool{true, false} {
		cfg := config.Default()
		artioDecodeDefaults(&cfg)
		cfg.FastPath = fast
		cfg.RecordFormat = config.FormatFixed
		var out bytes.Buffer
		open := func(int) (io.WriteCloser, error) { return nopCloser{&out}, nil }
		if _, err := runDecode(cb, bytes.NewReader(data), open, true, 0, cfg); err != nil {
			t.Fatalf("fast=%v: %v", fast, err)
		}
		rdr, err := file.NewParquetReader(bytes.NewReader(out.Bytes()))
		if err != nil {
			t.Fatal(err)
		}
		fr, err := pqarrow.NewFileReader(rdr, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
		if err != nil {
			t.Fatal(err)
		}
		tbl, err := fr.ReadTable(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		want := map[string]string{"ps_up": "42000", "ps_down": "0.00042", "ps_dns": "-0.000123"}
		for i := 0; i < int(tbl.NumCols()); i++ {
			col := tbl.Column(i)
			var got string
			switch a := col.Data().Chunk(0).(type) {
			case *array.Decimal128:
				got = a.Value(0).ToString(a.DataType().(*arrow.Decimal128Type).Scale)
			default:
				got = a.ValueStr(0)
			}
			if got != want[col.Name()] {
				t.Errorf("fast=%v %s = %s, want %s", fast, col.Name(), got, want[col.Name()])
			}
		}
		tbl.Release()
	}

	root, err := copybook.Parse(cb)
	if err != nil {
		t.Fatal(err)
	}
	if err := copybook.Layout(root); err != nil {
		t.Fatal(err)
	}
	fields := manifest.FieldsFromNode(root)
	annotateWrittenTypes(fields, root, config.Default())
	types := map[string]string{}
	for _, f := range fields {
		types[f.Name] = f.IcebergType
	}
	for name, want := range map[string]string{"ps_up": "int", "ps_down": "decimal(5,5)", "ps_dns": "decimal(6,6)"} {
		if types[name] != want {
			t.Errorf("manifest %s iceberg type %q, want %q", name, types[name], want)
		}
	}
}
