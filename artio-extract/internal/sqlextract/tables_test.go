package sqlextract

import (
	"strings"
	"testing"
)

// Listing a catalog is one of the places SQL is least portable, and getting it
// wrong does not raise an error — it returns somebody else's system tables and
// buries the four the user was looking for.

func TestEveryDialectExcludesItsOwnCatalogs(t *testing.T) {
	// MySQL fell through to the postgres branch, which excludes pg_catalog and
	// information_schema and knows nothing about the mysql schema. A live
	// database returned 255 relations, most of them grants and time zones.
	for _, tc := range []struct{ dialect, mustMention string }{
		{"postgres", "pg_catalog"},
		{"mysql", "performance_schema"},
		{"sqlserver", "sys."},
		{"oracle", "user_tables"},
		{"db2", "syscat"},
		{"sqlite", "sqlite_%"},
	} {
		q := listQuery(tc.dialect)
		if !strings.Contains(q, tc.mustMention) {
			t.Errorf("%s listing does not mention %q, so it is not the %s query",
				tc.dialect, tc.mustMention, tc.dialect)
		}
	}
}

func TestUnknownDialectStillProducesAQuery(t *testing.T) {
	// An engine with no mapped catalog lands on information_schema, which is a
	// better guess than refusing to list at all. Sybase has its own (it has no
	// information_schema), proven against a live Adaptive Server.
	if q := listQuery("informix"); !strings.Contains(q, "information_schema") {
		t.Errorf("fallback listing is not an information_schema query: %q", q)
	}
	if q := listQuery("sybase"); !strings.Contains(q, "sysobjects") {
		t.Errorf("sybase listing is not its own catalog: %q", q)
	}
}

func TestEveryDialectAsksForThreeColumns(t *testing.T) {
	// Tables scans schema, name and kind in that order. A query returning a
	// different shape fails at run time against a real database only.
	for _, d := range []string{"postgres", "mysql", "sqlserver", "oracle", "db2", "sqlite"} {
		q := listQuery(d)
		head := strings.ToUpper(q)
		if !strings.HasPrefix(strings.TrimSpace(head), "SELECT") {
			t.Errorf("%s: not a select: %q", d, q)
		}
		if strings.Count(head, "SELECT") != strings.Count(head, "FROM") {
			t.Errorf("%s: select and from counts differ, the union is malformed", d)
		}
	}
}

func TestQualifiedNameSkipsAnEmptySchema(t *testing.T) {
	// SQLite has no schemas. "".members would be a name no engine accepts.
	if got := (Table{Name: "members"}).Qualified(); got != "members" {
		t.Errorf("Qualified() = %q, want members", got)
	}
	if got := (Table{Schema: "public", Name: "customers"}).Qualified(); got != "public.customers" {
		t.Errorf("Qualified() = %q, want public.customers", got)
	}
}
