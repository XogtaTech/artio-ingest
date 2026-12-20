package sqlextract

import (
	"context"
	"database/sql"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// wideDB is a SQLite table whose declared types say INTEGER and SMALLINT and
// whose values need 64 bits, which SQLite allows: its types are affinities.
func wideDB(t *testing.T) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "w.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`
		CREATE TABLE acct (id INTEGER, small SMALLINT);
		INSERT INTO acct VALUES (3000000000, 70000), (-3000000000, -70000), (7, 7);`); err != nil {
		t.Fatal(err)
	}
	return db
}

// A SQLite INTEGER above 2^31 was read as int32 and written as a different
// number (3000000000 became -1294967296). It must reach Parquet unchanged.
func TestSQLiteIntegersKeepTheirValue(t *testing.T) {
	db := wideDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	n, _, _, err := Extract(db, "SELECT id, small FROM acct", out, 100, nil)
	if err != nil {
		t.Fatal(err)
	}
	if n != 3 {
		t.Fatalf("rows = %d, want 3", n)
	}

	// Schema, which the authoring API writes into the contract, must say the
	// same as the extract, or the first run fails drift detection.
	sf, err := Schema(context.Background(), db, "SELECT id, small FROM acct")
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range sf {
		if f.PhysicalType != "int64" {
			t.Errorf("Schema %s: physical type %q, want int64", f.Name, f.PhysicalType)
		}
	}

	fh, err := os.Open(out)
	if err != nil {
		t.Fatal(err)
	}
	defer fh.Close()
	pr, err := file.NewParquetReader(fh)
	if err != nil {
		t.Fatal(err)
	}
	fr, err := pqarrow.NewFileReader(pr, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		t.Fatal(err)
	}
	tbl, err := fr.ReadTable(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	defer tbl.Release()
	want := map[string][]int64{
		"id":    {3000000000, -3000000000, 7},
		"small": {70000, -70000, 7},
	}
	for i := 0; i < int(tbl.NumCols()); i++ {
		col := tbl.Column(i)
		if col.DataType().ID() != arrow.INT64 {
			t.Fatalf("%s: Parquet type %s, want int64", col.Name(), col.DataType())
		}
		var got []int64
		for _, ch := range col.Data().Chunks() {
			got = append(got, ch.(*array.Int64).Int64Values()...)
		}
		w := want[col.Name()]
		if len(got) != len(w) {
			t.Fatalf("%s: %v, want %v", col.Name(), got, w)
		}
		for j := range w {
			if got[j] != w[j] {
				t.Errorf("%s[%d] = %d, want %d", col.Name(), j, got[j], w[j])
			}
		}
	}
}

// Any driver whose INTEGER or SMALLINT column hands back a value its type
// does not allow gets an error, not a wrapped number. Read narrow, the same
// SQLite rows are that case.
func TestAnOutOfRangeIntegerIsRefusedNotWrapped(t *testing.T) {
	db := wideDB(t)
	for _, q := range []string{"SELECT id FROM acct", "SELECT small FROM acct"} {
		rows, err := db.Query(q)
		if err != nil {
			t.Fatal(err)
		}
		r, err := newReader(rows, 100, false)
		if err != nil {
			t.Fatal(err)
		}
		rec, err := r.Next()
		if err == nil {
			rec.Release()
			t.Errorf("%s: read narrow without error; a value was wrapped", q)
		} else if !strings.Contains(err.Error(), "does not fit") {
			t.Errorf("%s: %v", q, err)
		}
		r.Close()
		rows.Close()
	}
}
