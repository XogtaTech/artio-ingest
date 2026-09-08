package main

import (
	"strings"
	"testing"
)

// A DSN goes into the run manifest, which is a record that gets copied around.
// Anything that reaches it having looked like a password must not still be one.
func TestSanitizeDSNMasksEveryShapeWeAreGiven(t *testing.T) {
	for _, c := range []struct{ name, dsn string }{
		{"postgres URL", "postgres://snook:hunter2@db.internal:5432/finance?sslmode=require"},
		{"URL with punctuation in the password", "postgres://snook:p%40ss:w0rd!@db:5432/finance"},
		{"libpq keyword/value", "host=db user=snook password=hunter2 dbname=finance"},
		{"ODBC", "DRIVER={SQL Server};SERVER=db;UID=snook;PWD=hunter2;DATABASE=finance"},

		// The two the old sanitiser missed.
		{"native MySQL, no scheme", "snook:hunter2@tcp(db.internal:3306)/finance?parseTime=true"},
		{"native MySQL over a socket", "snook:hunter2@unix(/tmp/mysql.sock)/finance"},
		{"libpq single-quoted with spaces", "host=db user=snook password='hunter 2 secret' dbname=finance"},
		{"libpq double-quoted with spaces", `host=db user=snook password="hunter 2 secret" dbname=finance`},
	} {
		got := sanitizeDSN(c.dsn)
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
		dsn  string
		keep []string
	}{
		{"postgres://snook:hunter2@db.internal:5432/finance?sslmode=require",
			[]string{"postgres://", "snook", "db.internal:5432", "finance", "sslmode=require"}},
		{"snook:hunter2@tcp(db.internal:3306)/finance?parseTime=true",
			[]string{"snook", "tcp(db.internal:3306)", "finance", "parseTime=true"}},
		{"host=db user=snook password=hunter2 dbname=finance",
			[]string{"host=db", "user=snook", "dbname=finance"}},
	} {
		got := sanitizeDSN(c.dsn)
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
	for _, dsn := range []string{
		"host=db dbname=finance sslmode=disable",
		"postgres://db.internal:5432/finance",
		"/var/lib/sqlite/finance.db",
		"DRIVER={SQL Server};SERVER=db;Trusted_Connection=yes",
	} {
		if got := sanitizeDSN(dsn); got != dsn {
			t.Errorf("sanitizeDSN(%q) = %q, want it unchanged", dsn, got)
		}
	}
}

// "tokenizer=" is not "token=".
func TestSanitizeDSNDoesNotMaskALookalikeKey(t *testing.T) {
	dsn := "host=db tokenizer=simple passwordless=yes"
	if got := sanitizeDSN(dsn); got != dsn {
		t.Errorf("= %q, want unchanged", got)
	}
}
