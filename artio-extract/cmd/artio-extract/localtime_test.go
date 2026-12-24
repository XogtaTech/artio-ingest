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

// extractSQL runs the sql command and loads its manifest.
func extractSQL(t *testing.T, driver, dsn, table string, args ...string) (*manifest.Manifest, string) {
	t.Helper()
	dir := t.TempDir()
	secret, mf := filepath.Join(dir, "dsn"), filepath.Join(dir, "m.json")
	if err := os.WriteFile(secret, []byte(dsn), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PARQ_DSN_FILE", secret)
	if rc := runSQL(append([]string{"-driver", driver, "-from-table", table, "-out", filepath.Join(dir, "out"), "-manifest", mf}, args...)); rc != 0 {
		t.Fatalf("exit %d", rc)
	}
	m, err := manifest.Load(mf)
	if err != nil {
		t.Fatal(err)
	}
	return m, mf
}

// A MySQL TIMESTAMP is an instant shown in the session's zone. New York shows
// 05:30Z on 1 November 2026 as 01:30 and 06:15Z, three quarters of an hour
// later, as 01:15: a run between them recorded 01:30, and none after it asked
// for the row at 01:15. Run with a MySQL or MariaDB
// started with --default-time-zone=America/New_York; CI's is.
func TestMySQLWindowsInTheRepeatedHour(t *testing.T) {
	base := os.Getenv("ARTIO_TEST_MYSQL_DSN")
	if base == "" {
		t.Skip("ARTIO_TEST_MYSQL_DSN not set")
	}
	for _, dsn := range []string{base + "?", base + "?parseTime=true&"} {
		t.Run(dsn[strings.LastIndex(dsn, "/"):], func(t *testing.T) {
			db, err := openSQL("mysql", dsn)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			table := fmt.Sprintf("artio_fold_%d", time.Now().UnixNano())
			exec := func(q string) {
				t.Helper()
				if _, err := db.Exec(q); err != nil {
					t.Fatalf("%s: %v", q, err)
				}
			}
			exec("CREATE TABLE " + table + " (id int, updated_at timestamp(6) NULL)")
			defer exec("DROP TABLE " + table)
			conn, err := db.Conn(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			insert := func(id int, utc string) {
				t.Helper()
				for _, q := range []string{"SET time_zone = '+00:00'", fmt.Sprintf("INSERT INTO %s VALUES (%d, '%s')", table, id, utc)} {
					if _, err := conn.ExecContext(t.Context(), q); err != nil {
						t.Fatalf("%s: %v", q, err)
					}
				}
			}
			insert(1, "2026-11-01 05:10:00.5")
			insert(2, "2026-11-01 05:30:00.25")
			args := []string{"-watermark-column", "updated_at"}
			read := 0
			for i, w := range []struct {
				id int
				at string // when row id is written; the run is a minute later
			}{
				{3, "2026-11-01 05:45:00"}, // 01:45, the first time
				{4, "2026-11-01 06:15:00"}, // 01:15, the second
				{5, "2026-11-01 07:30:00"}, // 02:30
				{6, "2026-11-01 07:40:00"},
				{7, "2026-12-24 12:00:00"},
			} {
				insert(w.id, w.at)
				at, err := time.Parse(time.DateTime, w.at)
				if err != nil {
					t.Fatal(err)
				}
				// The server's clock, for this session.
				now := fmt.Sprintf("%stimestamp=%d", dsn, at.Unix()+60)
				m, mf := extractSQL(t, "mysql", now, table, args...)
				read += m.Output.Rows
				t.Logf("run %d: %d rows to %s", i+1, m.Output.Rows, m.Watermark.Value)
				args = []string{"-since-manifest", mf}
			}
			if read != 7 {
				t.Errorf("five runs read %d rows of 7", read)
			}
			// Every row is in the hour, and the hour is over.
			exec("DELETE FROM " + table + " WHERE id > 4")
			m, mf := extractSQL(t, "mysql", dsn, table, "-watermark-column", "updated_at")
			if m.Output.Rows != 4 {
				t.Errorf("after the hour: %d rows, want 4", m.Output.Rows)
			}
			if m, _ = extractSQL(t, "mysql", dsn, table, "-since-manifest", mf); m.Output.Rows != 0 {
				t.Errorf("the next run read %d of them again", m.Output.Rows)
			}
		})
	}
}

// Db2's and Sybase's drivers build a time in time.Local, which on a day the
// host's clocks change is not the time the column holds.
func TestNoDriverReadsTimesInTheHostsZone(t *testing.T) {
	home := time.Local
	defer func() { time.Local = home }()
	for _, drv := range []string{"tds", "go_ibm_db"} {
		time.Local = time.FixedZone("host", -5*3600)
		if db, err := openDriver(drv, ""); err == nil { // go_ibm_db is not in this build
			db.Close()
		}
		if time.Local != time.UTC {
			t.Errorf("%s reads times in the host's zone", drv)
		}
	}
}

// A window over a column with ties is not the same rows twice: 200,000 rows on
// seven dates, cut in four, came back as 200,000 rows with 12,734 of them lost
// and as many read twice.
func TestAParallelReadOfRepeatedTimesLosesNothing(t *testing.T) {
	db, s := bulkTestDB(t)
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: s is the artio_bulk_test_<UnixNano> schema bulkTestDB just created
	if _, err := db.Exec("CREATE TABLE " + s + ".t AS SELECT i AS id, timestamp '2026-01-01' + (i % 7) * interval '1 day' AS day, " +
		"timestamp '2026-01-01' + i * interval '1 second' AS at, md5(i::text) AS h FROM generate_series(1, 200000) i"); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		args  []string
		parts int
	}{
		{[]string{"-partition-column", "day"}, 1},
		{[]string{"-partition-column", "at"}, 4},
		{[]string{"-partition-column", "id", "-split-strategy", string(sqlextract.StrategyPagination)}, 4},
	} {
		m, _ := extractSQL(t, "postgres", os.Getenv(bulkTestDSNEnv), s+".t", append(c.args, "-parallel", "4")...)
		if len(m.Output.Parts) != c.parts || m.Output.Rows != 200000 {
			t.Errorf("%v: %d rows in %d parts, want 200000 in %d", c.args, m.Output.Rows, len(m.Output.Parts), c.parts)
		}
	}
}
