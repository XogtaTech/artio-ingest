package legacyenv

import (
	"bytes"
	"os"
	"os/exec"
	"strings"
	"testing"
)

func TestLegacySnookVariablesAreCopied(t *testing.T) {
	t.Setenv("SNOOK_LEGACY_PROBE", "old")
	t.Setenv("ARTIO_KEPT_PROBE", "new")
	t.Setenv("SNOOK_KEPT_PROBE", "old")
	t.Setenv("ARTIO_EMPTY_PROBE", "")
	t.Setenv("SNOOK_EMPTY_PROBE", "old")
	os.Unsetenv("ARTIO_LEGACY_PROBE")
	t.Cleanup(func() { os.Unsetenv("ARTIO_LEGACY_PROBE") })

	var warn bytes.Buffer
	Copy(&warn)

	if got := os.Getenv("ARTIO_LEGACY_PROBE"); got != "old" {
		t.Fatalf("ARTIO_LEGACY_PROBE = %q, want the SNOOK_ value", got)
	}
	if got := os.Getenv("ARTIO_KEPT_PROBE"); got != "new" {
		t.Fatalf("ARTIO_KEPT_PROBE = %q: an ARTIO_ value must not be overwritten", got)
	}
	if got, set := os.LookupEnv("ARTIO_EMPTY_PROBE"); !set || got != "" {
		t.Fatalf("ARTIO_EMPTY_PROBE = %q: an ARTIO_ variable set to empty is still set", got)
	}
	want := "warning: SNOOK_LEGACY_PROBE is deprecated and will be removed; set ARTIO_LEGACY_PROBE instead\n"
	if !strings.Contains(warn.String(), want) {
		t.Errorf("warnings = %q, want them to include %q", warn.String(), want)
	}
	if strings.Contains(warn.String(), "KEPT_PROBE") || strings.Contains(warn.String(), "EMPTY_PROBE") {
		t.Errorf("warnings = %q: nothing was copied for those, so nothing should be said", warn.String())
	}
}

// The copy is done by the time an importer's own code runs, which is the
// whole reason it is an init rather than a function each command calls.
func TestCopyRunsAtInit(t *testing.T) {
	if os.Getenv("ARTIO_LEGACYENV_INIT_CHILD") == "1" {
		if os.Getenv("ARTIO_INIT_PROBE") != "from-snook" {
			os.Exit(3)
		}
		os.Exit(0)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestCopyRunsAtInit$")
	cmd.Env = append(os.Environ(), "ARTIO_LEGACYENV_INIT_CHILD=1", "SNOOK_INIT_PROBE=from-snook")
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("child saw no ARTIO_INIT_PROBE at test start (%v): %s", err, out)
	}
	if !strings.Contains(string(out), "SNOOK_INIT_PROBE is deprecated") {
		t.Errorf("child output %q lacks the deprecation warning", out)
	}
}
