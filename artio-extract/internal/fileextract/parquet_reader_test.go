package fileextract

import (
	"io"
	"path/filepath"
	"testing"
)

// A Parquet source with a protected column is read record by record, not
// copied. That path handed arrow-go a nil context, which its concurrent
// column readers cannot take: every such source panicked the extract
// ("cannot create context from nil parent") while one with nothing protected
// was copied and passed.
func TestAParquetSourceIsReadRecordByRecord(t *testing.T) {
	dir := t.TempDir()
	src := write(t, "in.csv", "id,name,city\n1,Ada,London\n2,Alan,Wilmslow\n3,Grace,Arlington\n")
	pq := filepath.Join(dir, "in.parquet")
	if _, err := Convert(src, pq, CSV, nil); err != nil {
		t.Fatal(err)
	}
	r, err := NewParquetReader(pq, 2)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if len(r.Fields()) != 3 {
		t.Fatalf("fields %v", r.Fields())
	}
	rows := int64(0)
	for {
		rec, err := r.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		rows += rec.NumRows()
		rec.Release()
	}
	if rows != 3 {
		t.Fatalf("read %d rows, want 3", rows)
	}
}
