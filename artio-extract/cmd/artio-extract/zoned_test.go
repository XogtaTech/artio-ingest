package main

import (
	"database/sql"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

func TestZonedBoundNamesItsOffset(t *testing.T) {
	for _, tc := range []struct{ drv, v, want string }{
		{"pgx", "2026-06-01T10:10:00+00:00", "TIMESTAMPTZ '2026-06-01 10:10:00+00:00'"},
		{"oracle", "2026-06-01T10:10:00.5+00:00", "TIMESTAMP '2026-06-01 10:10:00.5 +00:00'"},
		{"sqlserver", "2026-06-01T10:10:00+00:00", "CAST('2026-06-01 10:10:00 +00:00' AS datetimeoffset)"},
		// Recorded by an earlier version: the earlier of the two readings.
		{"pgx", "2026-06-01T15:40:00+05:30", "LEAST(TIMESTAMPTZ '2026-06-01 15:40:00', TIMESTAMPTZ '2026-06-01 10:10:00+00:00')"},
		{"pgx", "2026-06-01T10:10:00Z", "LEAST(TIMESTAMPTZ '2026-06-01 10:10:00', TIMESTAMPTZ '2026-06-01 10:10:00+00:00')"},
		{"sqlserver", "2026-06-01T15:40:00+05:30", "CAST('2026-06-01 10:10:00 +00:00' AS datetimeoffset)"},
		{"sqlserver", "2026-06-01T06:10:00-04:00", "CAST('2026-06-01 06:10:00 +00:00' AS datetimeoffset)"},
	} {
		if got, err := watermarkBound(tc.drv, tc.v, sqlextract.BoundInstant); err != nil || got != tc.want {
			t.Errorf("%s %s: %s (%v), want %s", tc.drv, tc.v, got, err, tc.want)
		}
	}
	// No offset named, or no zone in the column: as before.
	if got, _ := watermarkBound("pgx", "2026-06-01 10:10:00", sqlextract.BoundInstant); got != "'2026-06-01 10:10:00'" {
		t.Errorf("a bound with no offset: %s", got)
	}
	if got, _ := watermarkBound("pgx", "2026-06-01T10:10:00Z", sqlextract.BoundValue); got != "'2026-06-01 10:10:00'" {
		t.Errorf("a column with no zone: %s", got)
	}
}

// A row that arrives between two incremental runs is read by the second, in
// whatever zone the extracting host, the database and the stored values are,
// and when an earlier version recorded the first run's watermark. Each engine
// runs when its variable names a database; CI sets Postgres's.
func TestWindowsLeaveNoGapAcrossZones(t *testing.T) {
	for _, e := range []struct{ drv, env, typ, lit string }{
		{"pgx", bulkTestDSNEnv, "timestamptz", "TIMESTAMPTZ '%s'"},
		{"sqlserver", "ARTIO_TEST_MSSQL_DSN", "datetimeoffset", "CAST('%s' AS datetimeoffset)"},
		{"oracle", "ARTIO_TEST_ORACLE_DSN", "timestamp with time zone", "TIMESTAMP '%s'"},
	} {
		t.Run(e.drv, func(t *testing.T) {
			dsn := os.Getenv(e.env)
			if dsn == "" {
				t.Skip(e.env + " not set")
			}
			home := time.Local
			defer func() { time.Local = home }()
			for _, host := range []string{"UTC", "Asia/Kolkata", "America/New_York"} {
				for _, stored := range []string{"+00:00", "+05:30", "-04:00"} {
					for _, legacy := range []bool{false, true} {
						loc, err := time.LoadLocation(host)
						if err != nil {
							t.Fatal(err)
						}
						time.Local = loc
						t.Run(fmt.Sprintf("%s/%s/legacy=%v", host, stored, legacy), func(t *testing.T) {
							windowsLeaveNoGap(t, e.drv, dsn, e.typ, e.lit, stored, legacy)
						})
					}
				}
			}
		})
	}
}

func windowsLeaveNoGap(t *testing.T, drv, dsn, typ, lit, offset string, legacy bool) {
	db, err := openDriver(drv, dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	table := fmt.Sprintf("artio_zoned_%d", time.Now().UnixNano())
	run := func(q string) {
		t.Helper()
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: every part is a literal of this file or a table name made above
		if _, err := db.Exec(q); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	run("CREATE TABLE " + table + " (id int, updated_at " + typ + ")")
	defer run("DROP TABLE " + table)
	at, err := time.Parse(time.RFC3339, "2026-06-01T10:00:00Z")
	if err != nil {
		t.Fatal(err)
	}
	zone, err := time.Parse("-07:00", offset)
	if err != nil {
		t.Fatal(err)
	}
	insert := func(id int, minutes int) {
		v := at.Add(time.Duration(minutes) * time.Minute).In(zone.Location()).Format("2006-01-02 15:04:05 -07:00")
		run(fmt.Sprintf("INSERT INTO %s VALUES (%d, "+lit+")", table, id, v))
	}
	max := func() string {
		v, valid, kind, err := sqlextract.MaxValue(db, "SELECT * FROM "+table, "updated_at")
		if err != nil || !valid || kind != sqlextract.BoundInstant {
			t.Fatalf("max: %q valid=%v kind=%v err=%v", v, valid, kind, err)
		}
		return v
	}
	count := func(conds ...string) (n int) {
		t.Helper()
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only, as run above
		if err := db.QueryRow("SELECT COUNT(*) FROM " + table + " WHERE " + strings.Join(conds, " AND ")).Scan(&n); err != nil {
			t.Fatalf("%v: %v", conds, err)
		}
		return n
	}
	bound := func(op, v string) string {
		t.Helper()
		l, err := watermarkBound(drv, v, sqlextract.BoundInstant)
		if err != nil {
			t.Fatal(err)
		}
		return "updated_at " + op + " " + l
	}
	for i := 1; i <= 10; i++ {
		insert(i, i)
	}
	first := max()
	upper := bound("<=", first)
	if legacy {
		// What v1.8.3 recorded, and the bound it then read up to.
		var v time.Time
		if err := oldMax(drv, table, &v); err != nil {
			t.Fatal(err)
		}
		first = v.Format(time.RFC3339Nano)
		l, err := boundLiteral(drv, first)
		if err != nil {
			t.Fatal(err)
		}
		upper = "updated_at <= " + l
	}
	read := count(upper)
	insert(11, 70) // an hour after the first run's last
	second := max()
	read += count(bound(">", first), bound("<=", second))
	insert(12, 1500)
	read += count(bound(">", second), bound("<=", max()))
	if read != 12 {
		t.Errorf("three runs read %d rows of 12 (first watermark %s)", read, first)
	}
}

// oldMax reads the maximum as the driver alone returns it.
func oldMax(drv, table string, v *time.Time) error {
	db, err := sql.Open(drv, os.Getenv(map[string]string{"pgx": bulkTestDSNEnv, "sqlserver": "ARTIO_TEST_MSSQL_DSN", "oracle": "ARTIO_TEST_ORACLE_DSN"}[drv]))
	if err != nil {
		return err
	}
	defer db.Close()
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- test-only: the table is the one this test made
	return db.QueryRow("SELECT MAX(updated_at) FROM " + table).Scan(v)
}

// The same row is the same text from any host.
func TestTimestamptzTextIsUTC(t *testing.T) {
	dsn := os.Getenv(bulkTestDSNEnv)
	if dsn == "" {
		t.Skip(bulkTestDSNEnv + " not set")
	}
	home := time.Local
	defer func() { time.Local = home }()
	time.Local = time.FixedZone("host", 5*3600+1800)
	db, err := openDriver("pgx", dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var got string
	if err := db.QueryRow("SELECT TIMESTAMPTZ '2026-06-01 10:10:00+00'").Scan(&got); err != nil || got != "2026-06-01T10:10:00Z" {
		t.Fatalf("read %q (%v)", got, err)
	}
}
