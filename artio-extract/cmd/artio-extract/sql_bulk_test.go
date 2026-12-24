package main

import (
	"bytes"
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// The -bulk tests need a Postgres. They run against the one
// ARTIO_TEST_PG_DSN names, in a schema of their own that they drop afterwards,
// and are skipped when it is unset; CI sets it (the extract-postgres job):
//
//	docker run -d --name artio-pg-test -e POSTGRES_PASSWORD=pw -p 127.0.0.1:55432:5432 postgres:17
//	ARTIO_TEST_PG_DSN='postgres://postgres:pw@127.0.0.1:55432/postgres?sslmode=disable' go test ./cmd/artio-extract -run Bulk
const bulkTestDSNEnv = "ARTIO_TEST_PG_DSN"

func bulkTestDB(t *testing.T) (*sql.DB, string) {
	t.Helper()
	dsn := os.Getenv(bulkTestDSNEnv)
	if dsn == "" {
		t.Skip(bulkTestDSNEnv + " not set; -bulk needs a live Postgres")
	}
	db, err := openDriver("pgx", dsn)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	schema := fmt.Sprintf("artio_bulk_test_%d", time.Now().UnixNano())
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: schema is artio_bulk_test_<UnixNano>, built by fmt.Sprintf above, no external input
	if _, err := db.Exec("CREATE SCHEMA " + schema); err != nil {
		t.Fatal(err)
	}
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: drops the artio_bulk_test_<UnixNano> schema this helper just created
	t.Cleanup(func() { db.Exec("DROP SCHEMA " + schema + " CASCADE") })
	return db, schema
}

// bulkWithin runs bulkRead and fails the test, rather than hanging it, if it
// does not come back. The deadlock this guards against hung forever.
func bulkWithin(t *testing.T, db *sql.DB, query, out string) (int, error) {
	t.Helper()
	type result struct {
		n   int
		err error
	}
	ch := make(chan result, 1)
	go func() {
		n, _, err := bulkRead(context.Background(), db, query, out, 1000, nil)
		ch <- result{n, err}
	}()
	select {
	case r := <-ch:
		return r.n, r.err
	case <-time.After(60 * time.Second):
		t.Fatalf("bulkRead did not return within 60s (deadlock?): %s", query)
		return 0, nil
	}
}

// -bulk writes the same Parquet as the ordinary read, for every type —
// including interval, arrays and bool, which used to hang it (interval,
// arrays) or write a different column type than the manifest declared (bool).
func TestBulkMatchesTheOrdinaryRead(t *testing.T) {
	db, s := bulkTestDB(t)
	for _, stmt := range []string{
		"CREATE TYPE " + s + ".mood AS ENUM ('ok', 'sad')",
		"CREATE DOMAIN " + s + ".posint AS int4 CHECK (VALUE > 0)",
		"CREATE TYPE " + s + ".pair AS (a int, b text)",
		`CREATE TABLE ` + s + `.t (
			id int4, small int2, big int8, r real, d double precision,
			num numeric(12,2), n numeric, txt text, vc varchar(20), ch char(5), flag bool,
			dt date, ts timestamp, tstz timestamptz, tm time, tz timetz, iv interval,
			u uuid, by bytea, js jsonb, j json, x xml, ip inet, cidr cidr, m money,
			arr int4[], a8 int8[], at text[], rg int4range, en ` + s + `.mood,
			dm ` + s + `.posint, cp ` + s + `.pair, o oid, bt bit(4), "Mixed Case" text)`,
		`INSERT INTO ` + s + `.t VALUES
			(1, 1, 10000000000, 1.5, 2.25, 1234.56, 'NaN', 'hello', 'v1', 'ab', true,
			 '2024-01-02', '2024-01-02 03:04:05.123456', '2024-01-02 03:04:05+00', '12:34:56.5',
			 '12:00:00+02', '1 day 02:03:04', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', '\xdeadbeef',
			 '{"a": 1}', '{"b":[1, 2]}', '<a>1</a>', '192.168.1.1', '10.0.0.0/8', 12.5,
			 '{1,2,3}', '{1,NULL,3}', '{"a b",c,NULL}', '[1,5)', 'sad', 7, row(1, 'x y'), 42,
			 B'1010', 'mc'),
			(2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
			 NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
			 NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
			(3, -5, -1, -0.25, 1e300, -0.01, '-Infinity', 'ünï', 'x', '     ', false,
			 '1999-12-31', '1970-01-01 00:00:00', '2030-06-30 23:59:59.999999+05', '00:00:00',
			 '00:00:00-11', '-3 mons 2 days', '00000000-0000-0000-0000-000000000000', '\x',
			 '[]', '{}', '', '::1', '::/0', -1, '{}', '{}', '{}', 'empty', 'ok', 1,
			 row(NULL, NULL), 0, B'0000', '')`,
		"INSERT INTO " + s + ".t (id, flag, iv, arr, txt) SELECT i, i % 3 = 0, " +
			"make_interval(secs => i), ARRAY[i, i * 2], md5(i::text) FROM generate_series(4, 2600) i",
	} {
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}

	for _, q := range []string{
		"SELECT * FROM " + s + ".t ORDER BY id",
		// The three types of the original report, on their own.
		"SELECT id, iv FROM " + s + ".t ORDER BY id",
		"SELECT id, arr FROM " + s + ".t ORDER BY id",
		"SELECT id, flag FROM " + s + ".t ORDER BY id",
		// Two result columns with one name.
		"SELECT a.id, b.id, a.iv FROM " + s + ".t a JOIN " + s + ".t b USING (id) ORDER BY 1",
	} {
		t.Run(q, func(t *testing.T) {
			dir := t.TempDir()
			plain, bulk := filepath.Join(dir, "plain.parquet"), filepath.Join(dir, "bulk.parquet")
			pn, pfields, _, err := sqlextract.ExtractSharded(db, q, plain, 1000, 0, nil)
			if err != nil {
				t.Fatalf("ordinary read: %v", err)
			}
			bn, err := bulkWithin(t, db, q, bulk)
			if err != nil {
				t.Fatalf("bulk read: %v", err)
			}
			if bn != pn {
				t.Fatalf("rows: bulk %d, ordinary %d", bn, pn)
			}
			pb, err := os.ReadFile(plain)
			if err != nil {
				t.Fatal(err)
			}
			bb, err := os.ReadFile(bulk)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(pb, bb) {
				t.Fatalf("Parquet differs between -bulk and the ordinary read (%d vs %d bytes)", len(bb), len(pb))
			}
			_, bfields, err := bulkRead(context.Background(), db, q, filepath.Join(dir, "again.parquet"), 1000, nil)
			if err != nil {
				t.Fatal(err)
			}
			if fmt.Sprint(fieldTypes(bfields)) != fmt.Sprint(fieldTypes(pfields)) {
				t.Fatalf("manifest types: bulk %v, ordinary %v", fieldTypes(bfields), fieldTypes(pfields))
			}
		})
	}
}

// Every failure comes back as an error, promptly: one the server raises
// mid-stream, one in the query, and one at the output — the last of which
// stops reading the pipe before the first row, which is the shape of the old
// deadlock.
func TestBulkFailuresReturn(t *testing.T) {
	db, _ := bulkTestDB(t)
	dir := t.TempDir()
	cases := []struct {
		name, query, out, want string
	}{
		{"server error mid-stream",
			"SELECT 1 / (i - 15000) AS x, make_interval(secs => i) AS iv, repeat('x', 200) AS pad " +
				"FROM generate_series(1, 20000) i",
			filepath.Join(dir, "a.parquet"), "division by zero"},
		{"bad query", "SELECT nosuch FROM generate_series(1, 3) g",
			filepath.Join(dir, "b.parquet"), "nosuch"},
		{"output unwritable",
			"SELECT i, make_interval(secs => i) AS iv, ARRAY[i] AS arr, repeat('x', 500) AS pad " +
				"FROM generate_series(1, 200000) i",
			filepath.Join(dir, "missing", "dir", "c.parquet"), "no such file"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			_, err := bulkWithin(t, db, c.query, c.out)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err = %v, want it to mention %q", err, c.want)
			}
		})
	}
	// The pool is still usable: no connection was left mid-COPY.
	var one int
	if err := db.QueryRow("SELECT 1").Scan(&one); err != nil || one != 1 {
		t.Fatalf("pool after failures: %v", err)
	}
}

func fieldTypes(fs []manifest.Field) []string {
	out := make([]string, len(fs))
	for i, f := range fs {
		out[i] = f.Name + ":" + f.Type
	}
	return out
}
