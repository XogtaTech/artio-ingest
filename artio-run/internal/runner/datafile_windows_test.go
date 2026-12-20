//go:build windows

package runner

import (
	"os/exec"
	"path/filepath"
	"testing"
)

// A junction is a reparse point filepath.EvalSymlinks leaves in place, so the
// resolved name still looks inside the landing directory. The handle's final
// path does not: a data file reached through a junction to outside the feed
// is refused; through one to inside it, admitted.
func TestMarkerDataFileThroughAJunction(t *testing.T) {
	dir := t.TempDir()
	landing := filepath.Join(dir, "landing")
	pattern := filepath.Join(landing, "card_txn_*.dat")
	writeFile(t, filepath.Join(dir, "outside", "secrets.json"), "secret")
	writeFile(t, filepath.Join(landing, "in", "card_txn_2026-09-04.dat"), "rows")

	junction := func(link, target string) {
		t.Helper()
		if out, err := exec.Command("cmd", "/c", "mklink", "/J", link, target).CombinedOutput(); err != nil {
			t.Fatalf("mklink /J: %v: %s", err, out)
		}
	}
	junction(filepath.Join(landing, "out"), filepath.Join(dir, "outside"))
	junction(filepath.Join(landing, "alias"), filepath.Join(landing, "in"))

	if err := markerNaming(t, landing, `out\secrets.json`).dataFileWithin(pattern); err == nil {
		t.Error("a junction out of the feed was admitted")
	}
	if err := markerNaming(t, landing, `alias\card_txn_2026-09-04.dat`).dataFileWithin(pattern); err != nil {
		t.Errorf("a junction to a file inside the feed: %v", err)
	}
}
