//go:build odbcsql

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// These read one Postgres twice, through psqlodbc and through the native
// driver, and need both ARTIO_TEST_PG_DSN and ARTIO_TEST_ODBC_DSN. CI's
// extract-postgres job sets them, and installs unixODBC and psqlodbc:
//
//	ARTIO_TEST_ODBC_DSN='Driver={PostgreSQL Unicode};Server=127.0.0.1;Port=55432;Database=postgres;UID=postgres;PWD=pw;BoolsAsChar=0' \
//	  go test -tags odbcsql ./cmd/artio-extract -run ODBC
func odbcTestDB(t *testing.T) (odbcDSN, schema string, exec func(string)) {
	t.Helper()
	odbcDSN = os.Getenv("ARTIO_TEST_ODBC_DSN")
	if odbcDSN == "" {
		t.Skip("ARTIO_TEST_ODBC_DSN not set")
	}
	db, schema := bulkTestDB(t)
	return odbcDSN, schema, func(stmt string) {
		t.Helper()
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}
}

const odbcTypesTable = `(id bigint NOT NULL, small smallint, n int, amt numeric(20,2), rate numeric(38,18),
	anynum numeric, r real, d double precision, flag boolean, c char(5), v varchar(20), t text,
	bin bytea, dt date, tm time, ts timestamp, u uuid)`

// Every value is the one the database holds. A numeric was read as float64
// and a timestamp in this host's zone: 123456789012345678.91 landed as
// 1.2345678901234568e+17, and 02:30 on the day New York's clocks go forward
// as 01:30.
func TestODBCValues(t *testing.T) {
	dsn, s, exec := odbcTestDB(t)
	newYork, err := time.LoadLocation("America/New_York")
	if err != nil {
		t.Fatal(err)
	}
	home := time.Local
	defer func() { time.Local = home }()
	time.Local = newYork
	exec("CREATE TABLE " + s + ".t " + odbcTypesTable)
	exec("INSERT INTO " + s + `.t VALUES
		(9223372036854775807, -5, -2147483648, 123456789012345678.91, 1234567890.123456789012345678,
		 0.1, 1.5, 0.1, true, 'ab', 'naïve 東京 😀', repeat('é😀', 9001), decode(repeat('00ff', 9001), 'hex'),
		 '2026-03-08', '02:30:00.123456', '2026-03-08 02:30:00.123456', '6f1c2b1e-0000-4000-8000-00000000000a')`)
	exec("INSERT INTO " + s + ".t (id) VALUES (2)")
	db, err := openSQL("odbc", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	q := "SELECT * FROM " + s + ".t ORDER BY id DESC"
	fields, err := sqlextract.Schema(t.Context(), db, q)
	if err != nil {
		t.Fatal(err)
	}
	var types []string
	for _, f := range fields {
		types = append(types, f.Name+" "+f.Type)
	}
	want := "id bigint,small smallint,n integer,amt numeric(20,2),rate numeric(38,18),anynum numeric(28,6)," +
		"r real,d double,flag bit,c char(5),v varchar(20),t clob,bin blob,dt date,tm time,ts timestamp,u uuid"
	if got := strings.Join(types, ","); got != want {
		t.Errorf("types\n got %s\nwant %s", got, want)
	}
	_, got, err := sqlextract.Sample(t.Context(), db, q, 10)
	if err != nil || len(got) != 2 {
		t.Fatalf("%d rows, %v", len(got), err)
	}
	for col, want := range map[string]string{
		"id": "9223372036854775807", "small": "-5", "n": "-2147483648",
		"amt": "123456789012345678.91", "rate": "1234567890.123456789012345678", "anynum": "0.1",
		"r": "1.5", "d": "0.1", "flag": "true", "c": "ab   ", "v": "naïve 東京 😀",
		"t": strings.Repeat("é😀", 9001), "bin": strings.Repeat("\x00\xff", 9001),
		"dt": "2026-03-08", "tm": "02:30:00.123456", "ts": "2026-03-08 02:30:00.123456",
		"u": "6f1c2b1e-0000-4000-8000-00000000000a",
	} {
		if got[0][col] != want {
			t.Errorf("%s: %.60q, want %.60q", col, got[0][col], want)
		}
		if col != "id" && got[1][col] != "" {
			t.Errorf("%s: a NULL read as %q", col, got[1][col])
		}
	}
}

// The command, through three incremental windows and a parallel read.
func TestODBCIncrementalAndParallel(t *testing.T) {
	dsn, s, exec := odbcTestDB(t)
	exec("CREATE TABLE " + s + ".t (id int, amt numeric(12,2), updated_at timestamp)")
	rows := func(from, to int) {
		exec(fmt.Sprintf("INSERT INTO %s.t SELECT i, i + 0.25, timestamp '2026-03-08 01:59:00' + i * interval '1 second' "+
			"FROM generate_series(%d, %d) i", s, from, to))
	}
	dir := t.TempDir()
	secret := filepath.Join(dir, "dsn")
	if err := os.WriteFile(secret, []byte(dsn), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PARQ_DSN_FILE", secret)
	extract := func(out string, args ...string) *manifest.Manifest {
		t.Helper()
		out = filepath.Join(dir, out)
		mf := out + ".json"
		if rc := runSQL(append([]string{"-driver", "odbc", "-from-table", s + ".t", "-out", out, "-manifest", mf}, args...)); rc != 0 {
			t.Fatalf("%s: exit %d", out, rc)
		}
		m, err := manifest.Load(mf)
		if err != nil {
			t.Fatal(err)
		}
		return m
	}
	read := 0
	args := []string{"-watermark-column", "updated_at"}
	for i, upTo := range []int{100, 250, 251} {
		rows(read+1, upTo)
		m := extract(fmt.Sprintf("w%d.parquet", i), args...)
		if m.Output.Rows != upTo-read {
			t.Fatalf("window %d read %d rows, want %d (watermark %+v)", i, m.Output.Rows, upTo-read, m.Watermark)
		}
		read = upTo
		args = []string{"-since-manifest", filepath.Join(dir, fmt.Sprintf("w%d.parquet.json", i))}
	}
	if m := extract("w3.parquet", "-since-manifest", filepath.Join(dir, "w2.parquet.json")); m.Output.Rows != 0 {
		t.Errorf("an empty window read %d rows", m.Output.Rows)
	}
	m := extract("parts", "-parallel", "4", "-partition-column", "id")
	if m.Output.Rows != read || len(m.Output.Parts) != 4 {
		t.Errorf("parallel: %d rows in %d parts, want %d in 4", m.Output.Rows, len(m.Output.Parts), read)
	}
	if strings.Contains(m.Source.DSN, "test") {
		t.Errorf("the manifest holds the password: %s", m.Source.DSN)
	}
}

// A refused password is told from a refused connection: only the first is
// tried again with the credential before a rotation.
func TestODBCRefusedPassword(t *testing.T) {
	dsn, _, _ := odbcTestDB(t)
	db, err := openSQL("odbc", dsn+";PWD=wrong")
	if err == nil {
		db.Close()
		t.Skip("the driver takes the first PWD")
	}
	if !isAuthError(err) {
		t.Errorf("not read as a refused credential: %v", err)
	}
}
