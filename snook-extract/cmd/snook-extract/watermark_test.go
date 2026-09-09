package main

import "testing"

// A timestamp bound reaches Oracle as a TIMESTAMP literal, independent of
// NLS settings, and other engines as the ISO form; anything else is quoted.
func TestBoundLiteralRendersTimestampsPerEngine(t *testing.T) {
	goText := "2026-08-24 00:00:00 +0000 UTC" // what MAX() of a timestamp scans as
	if got, err := boundLiteral("oracle", goText); err != nil || got != "TIMESTAMP '2026-08-24 00:00:00'" {
		t.Fatalf("oracle: %s", got)
	}
	if got, err := boundLiteral("postgres", "2026-08-24 13:45:10.123456 +0000 UTC"); err != nil || got != "'2026-08-24 13:45:10.123456'" {
		t.Fatalf("postgres: %s", got)
	}
	if got, err := boundLiteral("oracle", "2026-08-24T13:45:10Z"); err != nil || got != "TIMESTAMP '2026-08-24 13:45:10'" {
		t.Fatalf("rfc3339: %s", got)
	}
	if got, err := boundLiteral("oracle", "1000042"); err != nil || got != "'1000042'" {
		t.Fatalf("numeric: %s", got)
	}
	if got, err := boundLiteral("mysql", "O'Neil"); err != nil || got != "'O''Neil'" {
		t.Fatalf("escaping: %s", got)
	}
}
