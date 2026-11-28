package ice

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

func writeParquet(t *testing.T, fields []arrow.Field) string {
	t.Helper()
	sch := arrow.NewSchema(fields, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for _, fb := range b.Fields() {
		fb.(*array.StringBuilder).Append("x")
	}
	rec := b.NewRecord()
	defer rec.Release()
	p := filepath.Join(t.TempDir(), "f.parquet")
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(sch, f, parquet.NewWriterProperties(), pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return p
}

func withID(name string, id string) arrow.Field {
	return arrow.Field{Name: name, Type: arrow.BinaryTypes.String, Nullable: true,
		Metadata: arrow.NewMetadata([]string{"PARQUET:field_id"}, []string{id})}
}

func TestFileFieldIDsMustNameTheTablesColumns(t *testing.T) {
	// The table as created from the day-1 feed: channel is 40, the reference
	// codes follow it.
	table := []SchemaField{{ID: 40, Name: "channel"}, {ID: 41, Name: "ref_code_01"}, {ID: 42, Name: "ref_code_02"}}

	// The day-1 file, numbered by position: agrees.
	same := writeParquet(t, []arrow.Field{withID("channel", "40"), withID("ref_code_01", "41"), withID("ref_code_02", "42")})
	if err := CheckFileFieldIDs(same, table); err != nil {
		t.Fatalf("ids that name the table's columns refused: %v", err)
	}
	// The day-4 file, a column added after channel and numbered by position
	// again: auth_channel now carries 41, which on the table is ref_code_01.
	shifted := writeParquet(t, []arrow.Field{withID("channel", "40"), withID("auth_channel", "41"), withID("ref_code_01", "42")})
	err := CheckFileFieldIDs(shifted, table)
	if err == nil || !strings.Contains(err.Error(), "FIELD_ID_MISMATCH") || !strings.Contains(err.Error(), "auth_channel carries id 41, which on the table is ref_code_01") {
		t.Fatalf("shifted ids accepted: %v", err)
	}
	// A file without ids is the name mapping's business, not this check's.
	plain := writeParquet(t, []arrow.Field{{Name: "channel", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "auth_channel", Type: arrow.BinaryTypes.String, Nullable: true}})
	if err := CheckFileFieldIDs(plain, table); err != nil {
		t.Fatalf("file without ids refused: %v", err)
	}
}
