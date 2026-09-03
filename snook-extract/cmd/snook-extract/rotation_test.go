package main

import (
	"errors"
	"testing"
)

func TestPreviousDSNSubstitutesTheRotatedCredential(t *testing.T) {
	t.Setenv("PARQ_DSN", "postgres://u:new@db/x")
	t.Setenv("PARQ_DSN_PREVIOUS", "postgres://u:old@db/x")
	if got := previousDSN("postgres://u:new@db/x"); got != "postgres://u:old@db/x" {
		t.Fatalf("plain: %q", got)
	}
	if got := previousDSN("postgres://u:new@db/x?sslmode=require"); got != "postgres://u:old@db/x?sslmode=require" {
		t.Fatalf("embedded: %q", got)
	}
	t.Setenv("PARQ_DSN_PREVIOUS", "")
	if got := previousDSN("anything"); got != "" {
		t.Fatalf("no previous: %q", got)
	}
}

func TestOnlyAuthenticationFailuresTriggerTheFallback(t *testing.T) {
	for msg, want := range map[string]bool{
		"pq: password authentication failed for user \"u\" (SQLSTATE 28P01)": true,
		"Error 1045: Access denied for user 'u'@'h' (using password: YES)":   true,
		"mssql: login error: Login failed for user 'u'.":                     true,
		"ORA-01017: invalid username/password; logon denied":                 true,
		"dial tcp 10.0.0.1:5432: connect: connection refused":                false,
		"relation \"x\" does not exist":                                      false,
	} {
		if got := isAuthError(errors.New(msg)); got != want {
			t.Errorf("%q: %v", msg, got)
		}
	}
}

func TestRedactErrHidesAPasswordInAURL(t *testing.T) {
	got := redactErr(errors.New(`open postgres://u:s3cret@db/x: refused`))
	if got != `open postgres://u:***@db/x: refused` {
		t.Fatalf("%q", got)
	}
}
