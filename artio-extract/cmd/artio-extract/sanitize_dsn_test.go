package main

import (
	"strings"
	"testing"
)

// A DSN goes into the run manifest, which is a record that gets copied around.
// Anything that reaches it having looked like a password must not still be one.
func TestSanitizeDSNMasksEveryShapeWeAreGiven(t *testing.T) {
	for _, c := range []struct{ name, driver, dsn string }{
		{"postgres URL", "postgres", "postgres://artio:hunter2@db.internal:5432/finance?sslmode=require"},
		{"URL with punctuation in the password", "postgres", "postgres://artio:p%40ss:w0rd!@db:5432/finance"},
		{"libpq keyword/value", "postgres", "host=db user=artio password=hunter2 dbname=finance"},
		{"ODBC", "odbc", "DRIVER={SQL Server};SERVER=db;UID=artio;PWD=hunter2;DATABASE=finance"},

		{"ODBC, braced with a semicolon", "odbc", "SERVER=db;UID=artio;PWD={hunter2;w0rd}}x};DATABASE=finance"},
		{"ODBC, a space in the value", "odbc", "SERVER=db;UID=artio;PWD=my hunter2;DATABASE=finance"},
		{"Db2, a space in the value", "db2", "HOSTNAME=db;UID=artio;PWD=my hunter2;DATABASE=finance"},

		// The two the old sanitiser missed.
		{"native MySQL, no scheme", "mysql", "artio:hunter2@tcp(db.internal:3306)/finance?parseTime=true"},
		{"native MySQL over a socket", "mysql", "artio:hunter2@unix(/tmp/mysql.sock)/finance"},
		{"libpq single-quoted with spaces", "postgres", "host=db user=artio password='hunter 2 secret' dbname=finance"},
		{"libpq double-quoted with spaces", "postgres", `host=db user=artio password="hunter 2 secret" dbname=finance`},
	} {
		got := sanitizeDSN(c.driver, c.dsn)
		if strings.Contains(got, "hunter") {
			t.Errorf("%s: the password survived: %s", c.name, got)
		}
		if strings.Contains(got, "w0rd") {
			t.Errorf("%s: the password survived: %s", c.name, got)
		}
		if !strings.Contains(got, "***") {
			t.Errorf("%s: nothing was masked: %s", c.name, got)
		}
	}
}

// A masked DSN still has to be worth reading: the manifest is how someone
// works out which database a run read from.
func TestSanitizeDSNKeepsWhatIdentifiesTheSource(t *testing.T) {
	for _, c := range []struct {
		driver string
		dsn    string
		keep   []string
	}{
		{"postgres", "postgres://artio:hunter2@db.internal:5432/finance?sslmode=require",
			[]string{"postgres://", "artio", "db.internal:5432", "finance", "sslmode=require"}},
		{"mysql", "artio:hunter2@tcp(db.internal:3306)/finance?parseTime=true",
			[]string{"artio", "tcp(db.internal:3306)", "finance", "parseTime=true"}},
		{"postgres", "host=db user=artio password=hunter2 dbname=finance",
			[]string{"host=db", "user=artio", "dbname=finance"}},
		{"odbc", "Driver={PostgreSQL Unicode};Server=db;UID=artio;PWD={a;b};Database=finance",
			[]string{"Driver={PostgreSQL Unicode}", "Server=db", "UID=artio", "Database=finance"}},
	} {
		got := sanitizeDSN(c.driver, c.dsn)
		for _, want := range c.keep {
			if !strings.Contains(got, want) {
				t.Errorf("masking %q removed %q: %s", c.dsn, want, got)
			}
		}
	}
}

// A DSN with no credentials in it must come through untouched, or a reader
// cannot tell a masked secret from a mangled host.
func TestSanitizeDSNLeavesACredentiallessDSNAlone(t *testing.T) {
	for _, tc := range []struct{ driver, dsn string }{
		{"postgres", "host=db dbname=finance sslmode=disable"},
		{"postgres", "postgres://db.internal:5432/finance"},
		{"sqlite", "/var/lib/sqlite/finance.db"},
		{"odbc", "DRIVER={SQL Server};SERVER=db;Trusted_Connection=yes"},
	} {
		dsn := tc.dsn
		if got := sanitizeDSN(tc.driver, dsn); got != dsn {
			t.Errorf("sanitizeDSN(%q) = %q, want it unchanged", dsn, got)
		}
	}
}

// "tokenizer=" is not "token=".
func TestSanitizeDSNDoesNotMaskALookalikeKey(t *testing.T) {
	dsn := "host=db tokenizer=simple passwordless=yes"
	if got := sanitizeDSN("postgres", dsn); got != dsn {
		t.Errorf("= %q, want unchanged", got)
	}
}
