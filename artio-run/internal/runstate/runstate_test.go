package runstate

import (
	"path/filepath"
	"testing"
	"time"
)

// Two runs that start at one time have a directory each.
func TestTwoRunsNeverShareADirectory(t *testing.T) {
	first := time.Date(2026, 12, 28, 0, 0, 0, 0, time.UTC)
	times := []time.Time{first, first, first, first.Add(time.Nanosecond)}
	now := func() time.Time { at := times[0]; times = times[1:]; return at }
	dir := filepath.Join(t.TempDir(), "customer", "runs")
	at1, run1, err := NewRunDir(dir, now)
	if err != nil {
		t.Fatal(err)
	}
	at2, run2, err := NewRunDir(dir, now)
	if err != nil {
		t.Fatal(err)
	}
	if run1 == run2 || !at2.After(at1) || filepath.Base(run2) <= filepath.Base(run1) {
		t.Fatalf("%s and %s", run1, run2)
	}
}
