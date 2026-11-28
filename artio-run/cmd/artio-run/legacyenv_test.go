package main

import (
	"os"
	"testing"
)

func TestLegacySnookVariablesAreCopied(t *testing.T) {
	t.Setenv("SNOOK_LEGACY_PROBE", "old")
	t.Setenv("ARTIO_KEPT_PROBE", "new")
	t.Setenv("SNOOK_KEPT_PROBE", "old")
	os.Unsetenv("ARTIO_LEGACY_PROBE")
	t.Cleanup(func() { os.Unsetenv("ARTIO_LEGACY_PROBE") })
	copyLegacyEnv()
	if got := os.Getenv("ARTIO_LEGACY_PROBE"); got != "old" {
		t.Fatalf("ARTIO_LEGACY_PROBE = %q, want the SNOOK_ value", got)
	}
	if got := os.Getenv("ARTIO_KEPT_PROBE"); got != "new" {
		t.Fatalf("ARTIO_KEPT_PROBE = %q: an ARTIO_ value must not be overwritten", got)
	}
}
