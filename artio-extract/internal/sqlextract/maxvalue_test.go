package sqlextract

import (
	"database/sql"
	"testing"
)

// An ISO timestamp kept as text is a text bound: MaxValue says so, and keeps
// the value exactly as the column holds it.
func TestMaxValueReportsText(t *testing.T) {
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	for _, s := range []string{
		"CREATE TABLE t (id INTEGER, updated_ts VARCHAR(19), n INTEGER)",
		"INSERT INTO t VALUES (1, '2026-12-28T09:00:00', 5), (2, '2026-12-28T21:12:00', 7)",
	} {
		if _, err := db.Exec(s); err != nil {
			t.Fatal(err)
		}
	}
	v, valid, kind, err := MaxValue(db, "SELECT * FROM t", "updated_ts")
	if err != nil || !valid || kind != BoundText || v != "2026-12-28T21:12:00" {
		t.Fatalf("text column: %q valid=%v kind=%v err=%v", v, valid, kind, err)
	}
	v, valid, kind, err = MaxValue(db, "SELECT * FROM t", "n")
	if err != nil || !valid || kind != BoundValue || v != "7" {
		t.Fatalf("integer column: %q valid=%v kind=%v err=%v", v, valid, kind, err)
	}
	if _, valid, _, err = MaxValue(db, "SELECT * FROM t WHERE id > 9", "n"); err != nil || valid {
		t.Fatalf("empty: valid=%v err=%v", valid, err)
	}
}
