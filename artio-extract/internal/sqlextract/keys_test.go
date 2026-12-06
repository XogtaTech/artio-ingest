package sqlextract

import (
	"context"
	"database/sql"
	"encoding/json"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

// A proposed key that is wrong is worse than none: it becomes the column a
// merge matches on. These pin what each kind of declaration turns into.

func keysFixture(t *testing.T) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "k.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	for _, stmt := range []string{
		`CREATE TABLE customer (id INTEGER PRIMARY KEY, email TEXT NOT NULL UNIQUE, name TEXT)`,
		// Key order (b, a) differs from column order (a, b).
		`CREATE TABLE line (a INT NOT NULL, b INT NOT NULL, qty INT, PRIMARY KEY (b, a))`,
		`CREATE TABLE multi (x INT, y INT, z INT, w INT, UNIQUE (x), UNIQUE (z, y))`,
		`CREATE UNIQUE INDEX multi_w ON multi (w)`,
		`CREATE UNIQUE INDEX multi_partial ON multi (x, w) WHERE w > 0`,
		`CREATE UNIQUE INDEX multi_expr ON multi (lower(x))`,
		`CREATE TABLE heap (a TEXT, b TEXT)`,
		`CREATE TABLE textkey (code TEXT PRIMARY KEY, label TEXT)`,
		`CREATE TABLE intalias (n INT PRIMARY KEY)`,
		`CREATE TABLE dup (k INTEGER NOT NULL, PRIMARY KEY (k))`,
		`CREATE UNIQUE INDEX dup_k ON dup (k)`,
		`CREATE VIEW v_customer AS SELECT * FROM customer`,
	} {
		if _, err := db.Exec(stmt); err != nil {
			t.Fatalf("%s: %v", stmt, err)
		}
	}
	return db
}

func keysByName(t *testing.T, db *sql.DB, schema, table string) map[string]TableKeys {
	t.Helper()
	ks, err := Keys(context.Background(), db, schema, table)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]TableKeys{}
	for _, k := range ks {
		out[k.Name] = k
	}
	return out
}

func TestKeysSQLite(t *testing.T) {
	db := keysFixture(t)
	got := keysByName(t, db, "", "")

	if _, ok := got["v_customer"]; ok {
		t.Error("a view was described; views declare no keys")
	}
	want := map[string]TableKeys{
		"customer": {PrimaryKey: []string{"id"}, Unique: [][]string{{"email"}},
			Identity: []string{"id"}, Rowversion: []string{}, NotNull: []string{"email"}},
		"line": {PrimaryKey: []string{"b", "a"}, Unique: [][]string{},
			Identity: []string{}, Rowversion: []string{}, NotNull: []string{"a", "b"}},
		"heap": {PrimaryKey: []string{}, Unique: [][]string{},
			Identity: []string{}, Rowversion: []string{}, NotNull: []string{}},
		// TEXT and INT primary keys are not rowid aliases.
		"textkey":  {PrimaryKey: []string{"code"}, Unique: [][]string{}, Identity: []string{}, Rowversion: []string{}, NotNull: []string{}},
		"intalias": {PrimaryKey: []string{"n"}, Unique: [][]string{}, Identity: []string{}, Rowversion: []string{}, NotNull: []string{}},
		// A unique index over the primary key's columns is not a second key.
		"dup": {PrimaryKey: []string{"k"}, Unique: [][]string{}, Identity: []string{"k"}, Rowversion: []string{}, NotNull: []string{"k"}},
	}
	for name, w := range want {
		g, ok := got[name]
		if !ok {
			t.Errorf("%s missing", name)
			continue
		}
		w.Name, w.Qualified = name, name
		if !reflect.DeepEqual(g, w) {
			t.Errorf("%s:\n got %+v\nwant %+v", name, g, w)
		}
	}

	// Separate uniques stay separate, composite ones keep key order, and
	// partial / expression indexes are not keys.
	m := got["multi"]
	uniq := map[string]bool{}
	for _, u := range m.Unique {
		uniq[strings.Join(u, ",")] = true
	}
	if len(m.Unique) != 3 || !uniq["x"] || !uniq["z,y"] || !uniq["w"] {
		t.Errorf("multi unique = %v, want [x] [z y] [w] (no partial, no expression)", m.Unique)
	}
}

func TestKeysNeverEmitsNull(t *testing.T) {
	db := keysFixture(t)
	ks, err := Keys(context.Background(), db, "", "heap")
	if err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(ks)
	if strings.Contains(string(b), ":null") {
		t.Errorf("null in %s", b)
	}
}

func TestKeysFilters(t *testing.T) {
	db := keysFixture(t)
	if got := keysByName(t, db, "", "line"); len(got) != 1 || got["line"].Name != "line" {
		t.Errorf("-from-table line gave %v", got)
	}
	// SQLite's only schema is reported as "", and is called main.
	if got := keysByName(t, db, "main", ""); len(got) != 6+1 {
		t.Errorf("-schema main gave %d tables, want 7", len(got))
	}
	if got := keysByName(t, db, "main", "main.customer"); len(got) != 1 {
		t.Errorf("-schema main -from-table main.customer gave %d tables, want 1", len(got))
	}
	if got := keysByName(t, db, "other", ""); len(got) != 0 {
		t.Errorf("-schema other gave %d tables, want 0", len(got))
	}
	ks, err := Keys(context.Background(), db, "nope", "")
	if err != nil || ks == nil {
		t.Errorf("an empty result must be [] not nil/error: %v %v", ks, err)
	}
}

func TestKeysSortedLikeTables(t *testing.T) {
	db := keysFixture(t)
	ks, err := Keys(context.Background(), db, "", "")
	if err != nil {
		t.Fatal(err)
	}
	for i := 1; i < len(ks); i++ {
		if ks[i-1].Name >= ks[i].Name {
			t.Errorf("not sorted: %s before %s", ks[i-1].Name, ks[i].Name)
		}
	}
}

func TestEveryKeysDialectHasQueries(t *testing.T) {
	for _, d := range []string{"postgres", "mysql", "sqlserver", "oracle", "db2", "sybase"} {
		q, ok := keysQueries(d)
		if !ok || q.keys == "" || q.columns == "" {
			t.Errorf("%s: no key queries", d)
		}
	}
	if _, ok := keysQueries("informix"); ok {
		t.Error("an engine with no mapped catalog must be refused, not guessed at")
	}
	if got := (ErrKeysUnsupported{"informix"}).Error(); got != "describe-keys is not supported for informix" {
		t.Errorf("message = %q", got)
	}
}

func TestAssembleKeepsUniquesSeparateAndDropsPKDuplicate(t *testing.T) {
	tk := &TableKeys{PrimaryKey: []string{}, Unique: [][]string{}, Identity: []string{}, Rowversion: []string{}, NotNull: []string{}}
	assemble(tk, map[string]*keyGroup{
		"P\x00pk":   {primary: true, parts: []keyPart{{"B", 2}, {"A", 1}}},
		"U\x00u1":   {parts: []keyPart{{"A", 2}, {"B", 1}}}, // same set as the PK
		"U\x00u2":   {parts: []keyPart{{"EMAIL", 1}}},
		"U\x00u3":   {parts: []keyPart{{"EMAIL", 1}}}, // index behind u2
		"U\x00expr": {broken: true, parts: []keyPart{{"X", 1}}},
	}, []colInfo{{name: "B", ord: 2, notNull: true}, {name: "A", ord: 1, notNull: true, identity: true}, {name: "RV", ord: 3, rowversion: true}})
	if !reflect.DeepEqual(tk.PrimaryKey, []string{"A", "B"}) {
		t.Errorf("pk = %v", tk.PrimaryKey)
	}
	if !reflect.DeepEqual(tk.Unique, [][]string{{"EMAIL"}}) {
		t.Errorf("unique = %v", tk.Unique)
	}
	if !reflect.DeepEqual(tk.NotNull, []string{"A", "B"}) || !reflect.DeepEqual(tk.Identity, []string{"A"}) || !reflect.DeepEqual(tk.Rowversion, []string{"RV"}) {
		t.Errorf("columns: %+v", tk)
	}
}
