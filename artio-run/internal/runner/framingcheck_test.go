package runner

import (
	"testing"
)

// The framing check refuses a run whose file contradicts its record_format.
// Without a way through, a file the check reads wrongly would have no way to
// run at all.
func TestSkipFramingCheckReachesTheExtract(t *testing.T) {
	c := unloadContract("rdw")
	c.Source.SkipFramingCheck = true

	argv, _, err := extractArgv(c, "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if !hasFlag(argv, "-skip-framing-check") {
		t.Fatalf("-skip-framing-check not passed; argv=%v", argv)
	}
}

// Default is to check. A run that quietly skipped it would be back to a
// blocked file returning one row per block and exit 0.
func TestTheFramingCheckIsOnByDefault(t *testing.T) {
	argv, _, err := extractArgv(unloadContract("rdw"), "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if hasFlag(argv, "-skip-framing-check") {
		t.Fatalf("the check was skipped without being asked; argv=%v", argv)
	}
}

func hasFlag(argv []string, flag string) bool {
	for _, a := range argv {
		if a == flag {
			return true
		}
	}
	return false
}
