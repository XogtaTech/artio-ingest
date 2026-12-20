package sqlextract

import (
	"database/sql"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/schema"
)

// widthDB is a SQLite table with each signed integer width declared. SQLite
// stores any integer whatever the declared type, so it can also hold values
// that do not fit the declaration.
func widthDB(t *testing.T, rows string) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "w.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`CREATE TABLE acct (s SMALLINT, i INTEGER, b BIGINT);
		INSERT INTO acct VALUES ` + rows); err != nil {
		t.Fatal(err)
	}
	return db
}

// The Parquet column keeps the declared width: Impala and Hive read a
// SMALLINT column only from INT32 annotated INT(16), and an INT only from
// INT32. The extremes of each width survive.
func TestDeclaredIntegerWidthsReachParquet(t *testing.T) {
	db := widthDB(t, `(-32768, -2147483648, -9223372036854775808),
		(32767, 2147483647, 9223372036854775807)`)
	out := filepath.Join(t.TempDir(), "out.parquet")
	if _, _, _, err := Extract(db, "SELECT s, i, b FROM acct", out, 100, nil); err != nil {
		t.Fatal(err)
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
	defer pr.Close()
	want := map[string]struct {
		phys parquet.Type
		bits int8
	}{
		"s": {parquet.Types.Int32, 16},
		"i": {parquet.Types.Int32, 32},
		"b": {parquet.Types.Int64, 64},
	}
	sc := pr.MetaData().Schema
	for i := 0; i < sc.NumColumns(); i++ {
		col := sc.Column(i)
		w := want[col.Name()]
		if col.PhysicalType() != w.phys {
			t.Errorf("%s: physical %s, want %s", col.Name(), col.PhysicalType(), w.phys)
		}
		lt, ok := col.LogicalType().(schema.IntLogicalType)
		if !ok || lt.BitWidth() != w.bits || !lt.IsSigned() {
			t.Errorf("%s: logical %s, want INT(%d, signed)", col.Name(), col.LogicalType(), w.bits)
		}
	}

	rg := pr.RowGroup(0)
	cr, _ := rg.Column(0)
	s := make([]int32, 2)
	defl := make([]int16, 2)
	cr.(*file.Int32ColumnChunkReader).ReadBatch(2, s, defl, nil)
	cr, _ = rg.Column(1)
	i32 := make([]int32, 2)
	cr.(*file.Int32ColumnChunkReader).ReadBatch(2, i32, defl, nil)
	cr, _ = rg.Column(2)
	i64 := make([]int64, 2)
	cr.(*file.Int64ColumnChunkReader).ReadBatch(2, i64, defl, nil)
	if s[0] != math.MinInt16 || s[1] != math.MaxInt16 ||
		i32[0] != math.MinInt32 || i32[1] != math.MaxInt32 ||
		i64[0] != math.MinInt64 || i64[1] != math.MaxInt64 {
		t.Errorf("extremes changed: smallint %v, integer %v, bigint %v", s, i32, i64)
	}
}

// A value outside its declared width was wrapped: SMALLINT 70000 became 4464
// and INTEGER 3000000000 became -1294967296, with nothing to say so. It is
// refused, naming the column, one past each end of each width.
func TestAnOutOfRangeIntegerIsRefusedNotWrapped(t *testing.T) {
	for _, tc := range []struct{ row, col string }{
		{"(32768, 0, 0)", `"s"`},
		{"(-32769, 0, 0)", `"s"`},
		{"(0, 2147483648, 0)", `"i"`},
		{"(0, -2147483649, 0)", `"i"`},
	} {
		db := widthDB(t, tc.row)
		out := filepath.Join(t.TempDir(), "out.parquet")
		_, _, _, err := Extract(db, "SELECT s, i, b FROM acct", out, 100, nil)
		if err == nil {
			t.Errorf("%s: extracted without error; the value was wrapped", tc.row)
			continue
		}
		if !strings.Contains(err.Error(), "does not fit") || !strings.Contains(err.Error(), tc.col) {
			t.Errorf("%s: %v", tc.row, err)
		}
	}
}
