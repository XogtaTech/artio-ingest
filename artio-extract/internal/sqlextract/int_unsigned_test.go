package sqlextract

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"io"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow/decimal128"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/schema"
)

// TINYINT and the unsigned integer types were read as strings. Each is now
// the Parquet type a CDP reader takes for it: TINYINT is INT32 annotated
// INT(8); UNSIGNED TINYINT, SMALLINT and MEDIUMINT are INT32; UNSIGNED INT is
// INT64; UNSIGNED BIGINT is DECIMAL(20,0).

type colWant struct {
	phys    parquet.Type
	bits    int8 // INT(bits, signed); 0 for the decimal
	iceberg string
}

var tinyUnsignedWant = map[string]colWant{
	"t":   {parquet.Types.Int32, 8, "int"},
	"ut":  {parquet.Types.Int32, 32, "int"},
	"us":  {parquet.Types.Int32, 32, "int"},
	"um":  {parquet.Types.Int32, 32, "int"},
	"ui":  {parquet.Types.Int64, 64, "long"},
	"ubi": {parquet.Types.FixedLenByteArray, 0, "decimal(20,0)"},
}

func unsignedDB(t *testing.T, rows string) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "u.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: rows are literals in this file, never input
	if _, err := db.Exec(`CREATE TABLE u (t TINYINT, ut TINYINT UNSIGNED, us SMALLINT UNSIGNED,
		um MEDIUMINT UNSIGNED, ui INT UNSIGNED, ubi BIGINT UNSIGNED);
		INSERT INTO u VALUES ` + rows); err != nil {
		t.Fatal(err)
	}
	return db
}

func checkIntSchema(t *testing.T, pr *file.Reader, want map[string]colWant) {
	t.Helper()
	sc := pr.MetaData().Schema
	for i := 0; i < sc.NumColumns(); i++ {
		col := sc.Column(i)
		w, ok := want[col.Name()]
		if !ok {
			continue
		}
		if col.PhysicalType() != w.phys {
			t.Errorf("%s: physical %s, want %s", col.Name(), col.PhysicalType(), w.phys)
		}
		if w.bits == 0 {
			dt, ok := col.LogicalType().(schema.DecimalLogicalType)
			if !ok || dt.Precision() != 20 || dt.Scale() != 0 {
				t.Errorf("%s: logical %s, want Decimal(20,0)", col.Name(), col.LogicalType())
			}
			continue
		}
		lt, ok := col.LogicalType().(schema.IntLogicalType)
		if !ok || lt.BitWidth() != w.bits || !lt.IsSigned() {
			t.Errorf("%s: logical %s, want INT(%d, signed)", col.Name(), col.LogicalType(), w.bits)
		}
	}
}

func openParquet(t *testing.T, path string) *file.Reader {
	t.Helper()
	fh, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { fh.Close() })
	pr, err := file.NewParquetReader(fh)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { pr.Close() })
	return pr
}

func int32Col(t *testing.T, rg *file.RowGroupReader, i, n int) []int32 {
	t.Helper()
	cr, err := rg.Column(i)
	if err != nil {
		t.Fatal(err)
	}
	out := make([]int32, n)
	cr.(*file.Int32ColumnChunkReader).ReadBatch(int64(n), out, make([]int16, n), nil)
	return out
}

func int64Col(t *testing.T, rg *file.RowGroupReader, i, n int) []int64 {
	t.Helper()
	cr, err := rg.Column(i)
	if err != nil {
		t.Fatal(err)
	}
	out := make([]int64, n)
	cr.(*file.Int64ColumnChunkReader).ReadBatch(int64(n), out, make([]int16, n), nil)
	return out
}

func decimalCol(t *testing.T, rg *file.RowGroupReader, i, n int) []string {
	t.Helper()
	cr, err := rg.Column(i)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]parquet.FixedLenByteArray, n)
	cr.(*file.FixedLenByteArrayColumnChunkReader).ReadBatch(int64(n), raw, make([]int16, n), nil)
	out := make([]string, n)
	for j, b := range raw {
		// Big-endian two's complement, as Parquet stores a decimal.
		var v decimal128.Num
		for _, c := range b {
			v = v.Mul(decimal128.FromU64(256)).Add(decimal128.FromU64(uint64(c)))
		}
		out[j] = v.BigInt().String()
	}
	return out
}

func TestTinyintAndUnsignedReachParquetTyped(t *testing.T) {
	db := unsignedDB(t, `(-128, 0, 0, 0, 0, 0),
		(127, 255, 65535, 16777215, 4294967295, 9223372036854775807)`)
	out := filepath.Join(t.TempDir(), "out.parquet")
	if _, _, _, err := Extract(db, "SELECT t, ut, us, um, ui, ubi FROM u", out, 100, nil); err != nil {
		t.Fatal(err)
	}
	pr := openParquet(t, out)
	checkIntSchema(t, pr, tinyUnsignedWant)
	// Schema, which a contract is written from, names the same types.
	sch, err := Schema(context.Background(), db, "SELECT t, ut, us, um, ui, ubi FROM u")
	if err != nil {
		t.Fatal(err)
	}
	for _, f := range sch {
		if w := tinyUnsignedWant[f.Name]; f.IcebergType != w.iceberg {
			t.Errorf("%s: Schema's iceberg type %q, want %q", f.Name, f.IcebergType, w.iceberg)
		}
	}

	rg := pr.RowGroup(0)
	if got := int32Col(t, rg, 0, 2); got[0] != math.MinInt8 || got[1] != math.MaxInt8 {
		t.Errorf("tinyint extremes: %v", got)
	}
	if got := int32Col(t, rg, 1, 2); got[0] != 0 || got[1] != math.MaxUint8 {
		t.Errorf("tinyint unsigned extremes: %v", got)
	}
	if got := int32Col(t, rg, 2, 2); got[0] != 0 || got[1] != math.MaxUint16 {
		t.Errorf("smallint unsigned extremes: %v", got)
	}
	if got := int32Col(t, rg, 3, 2); got[0] != 0 || got[1] != 1<<24-1 {
		t.Errorf("mediumint unsigned extremes: %v", got)
	}
	if got := int64Col(t, rg, 4, 2); got[0] != 0 || got[1] != math.MaxUint32 {
		t.Errorf("int unsigned extremes: %v", got)
	}
	if got := decimalCol(t, rg, 5, 2); got[0] != "0" || got[1] != "9223372036854775807" {
		t.Errorf("bigint unsigned: %v", got)
	}
}

// One past each end of each type is refused, naming the column. On main every
// one of these was extracted as a string.
func TestAnOutOfRangeTinyintOrUnsignedIsRefused(t *testing.T) {
	for _, tc := range []struct{ row, col string }{
		{"(128, 0, 0, 0, 0, 0)", `"t"`},
		{"(-129, 0, 0, 0, 0, 0)", `"t"`},
		{"(0, 256, 0, 0, 0, 0)", `"ut"`},
		{"(0, -1, 0, 0, 0, 0)", `"ut"`},
		{"(0, 0, 65536, 0, 0, 0)", `"us"`},
		{"(0, 0, -1, 0, 0, 0)", `"us"`},
		{"(0, 0, 0, 16777216, 0, 0)", `"um"`},
		{"(0, 0, 0, -1, 0, 0)", `"um"`},
		{"(0, 0, 0, 0, 4294967296, 0)", `"ui"`},
		{"(0, 0, 0, 0, -1, 0)", `"ui"`},
		{"(0, 0, 0, 0, 0, -1)", `"ubi"`},
		// SQLite cannot hold 2^64-1 as an integer and stores it as REAL; the
		// rounded value is refused, not written as a different number.
		{"(0, 0, 0, 0, 0, 18446744073709551615)", `"ubi"`},
	} {
		db := unsignedDB(t, tc.row)
		out := filepath.Join(t.TempDir(), "out.parquet")
		_, _, _, err := Extract(db, "SELECT t, ut, us, um, ui, ubi FROM u", out, 100, nil)
		if err == nil {
			t.Errorf("%s: extracted without error", tc.row)
			continue
		}
		if !strings.Contains(err.Error(), "does not fit") || !strings.Contains(err.Error(), tc.col) {
			t.Errorf("%s: %v", tc.row, err)
		}
	}
}

// A minimal database/sql driver whose type name contains "mssql", so the
// extractor takes it for SQL Server, where TINYINT is 0..255. It reports the
// type names SQL Server's and MySQL's drivers do and returns UNSIGNED BIGINT
// as uint64, as MySQL's and Sybase's drivers do: the full range of an
// unsigned 64-bit value, which SQLite cannot hold.
type mssqlFakeDriver struct{}
type mssqlFakeConn struct{}
type mssqlFakeRows struct{ i int }

var fakeRows = [][]driver.Value{
	{int64(0), uint64(0)},
	{int64(255), uint64(math.MaxUint64)},
	{nil, nil},
}

func (mssqlFakeDriver) Open(string) (driver.Conn, error) { return mssqlFakeConn{}, nil }
func (mssqlFakeConn) Prepare(string) (driver.Stmt, error) {
	return nil, driver.ErrSkip
}
func (mssqlFakeConn) Close() error              { return nil }
func (mssqlFakeConn) Begin() (driver.Tx, error) { return nil, driver.ErrSkip }
func (mssqlFakeConn) QueryContext(context.Context, string, []driver.NamedValue) (driver.Rows, error) {
	return &mssqlFakeRows{}, nil
}
func (*mssqlFakeRows) Columns() []string { return []string{"t", "ubi"} }
func (*mssqlFakeRows) Close() error      { return nil }
func (r *mssqlFakeRows) Next(dest []driver.Value) error {
	if r.i == len(fakeRows) {
		return io.EOF
	}
	copy(dest, fakeRows[r.i])
	r.i++
	return nil
}
func (*mssqlFakeRows) ColumnTypeDatabaseTypeName(i int) string {
	return []string{"TINYINT", "UNSIGNED BIGINT"}[i]
}

func init() { sql.Register("artio-test-mssqlfake", mssqlFakeDriver{}) }

func TestSQLServerTinyintIsUnsignedAndUnsignedBigintKeepsItsFullRange(t *testing.T) {
	db, err := sql.Open("artio-test-mssqlfake", "")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if !isSQLServer(db) {
		t.Fatalf("%s is not taken for SQL Server", driverName(db))
	}
	out := filepath.Join(t.TempDir(), "out.parquet")
	n, _, _, err := Extract(db, "SELECT t, ubi FROM x", out, 100, nil)
	if err != nil {
		t.Fatal(err)
	}
	if n != 3 {
		t.Fatalf("%d rows, want 3", n)
	}
	pr := openParquet(t, out)
	checkIntSchema(t, pr, map[string]colWant{
		"t":   {parquet.Types.Int32, 32, "int"},
		"ubi": {parquet.Types.FixedLenByteArray, 0, "decimal(20,0)"},
	})
	rg := pr.RowGroup(0)
	if got := int32Col(t, rg, 0, 2); got[0] != 0 || got[1] != 255 {
		t.Errorf("SQL Server tinyint: %v", got)
	}
	if got := decimalCol(t, rg, 1, 2); got[0] != "0" || got[1] != "18446744073709551615" {
		t.Errorf("unsigned bigint: %v", got)
	}
}
