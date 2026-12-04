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

// A text column's bound is compared as text, so it keeps the 'T' the column
// holds; rewritten as a timestamp, every later row of that day sorted after it.
func TestColumnBoundKeepsTextForm(t *testing.T) {
	if got, err := columnBound("sqlite", "2026-12-28T21:12:00", true); err != nil || got != "'2026-12-28T21:12:00'" {
		t.Fatalf("text: %q %v", got, err)
	}
	if got, err := columnBound("postgres", "2026-12-28T21:12:00Z", false); err != nil || got != "'2026-12-28 21:12:00'" {
		t.Fatalf("timestamp: %q %v", got, err)
	}
	if _, err := columnBound("mysql", `x\' OR 1=1`, true); err == nil {
		t.Fatal("a backslash in a text bound was accepted")
	}
}
