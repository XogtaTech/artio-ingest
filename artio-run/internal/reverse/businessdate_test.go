package reverse

import (
	"context"
	"strings"
	"testing"
)

// The business date is spliced into destination.path and sealed_export.path,
// and Orchestra can take it from a sender's control file: a value that is not
// a date must stop the run before anything is written.
func TestRunRefusesABusinessDateThatIsNotADate(t *testing.T) {
	c := &Contract{}
	c.Sealed = &SealedExport{Path: "settlement/${business_date}/cards.sealed"}
	for _, bad := range []string{"../../../etc", "2026-09-01/../../x", "tomorrow"} {
		err := Run(context.Background(), c, "", Options{StateDir: t.TempDir(), BusinessDate: bad})
		if err == nil || !strings.Contains(err.Error(), "is not YYYY-MM-DD") {
			t.Errorf("business date %q: got %v, want a refusal", bad, err)
		}
	}
}

func TestNormalizeBusinessDate(t *testing.T) {
	for in, want := range map[string]string{"": "", "2026-09-01": "2026-09-01", " 20260901 ": "2026-09-01"} {
		if got, err := normalizeBusinessDate(in); err != nil || got != want {
			t.Errorf("%q: got %q, %v; want %q", in, got, err, want)
		}
	}
}
