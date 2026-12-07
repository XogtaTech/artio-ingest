package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// A run that transmitted no lineage must not look like one that did. 113 runs
// wrote a valid document, sent none of it, and all reported success. The events
// still reach disk and the run still succeeds; this is a notice, not a failure.
func TestARunThatTransmittedNothingSaysSo(t *testing.T) {
	c := &contract.Contract{Name: "card_txn"}
	c.Destination.Catalog.URI = "http://localhost:8181"
	c.Destination.Table = "raw.card_txn"
	rm := &runManifest{
		NativeRunID:      "r1",
		OpenLineageRunID: "5a0b8dc1-0000-4000-8000-000000000000",
		Outcome:          "success",
	}
	dir := t.TempDir()

	err := emitLineage(c, rm, Options{LineageURL: ""}, dir)
	if err == nil {
		t.Fatal("a run with no collector reported success for sending nothing")
	}
	for _, want := range []string{"not transmitted", "no collector", "replayed"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("notice does not mention %q: %v", want, err)
		}
	}

	// Still on disk, which is what makes the message's replay advice true.
	path := filepath.Join(dir, "openlineage.json")
	b, readErr := os.ReadFile(path)
	if readErr != nil {
		t.Fatalf("events were not written: %v", readErr)
	}
	if !strings.Contains(string(b), "openlineage_events") {
		t.Fatalf("the file beside the manifest is not an event document: %s", b[:min(120, len(b))])
	}
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}
