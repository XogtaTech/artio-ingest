package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/XogtaTech/snook-run/internal/contract"
)

// A run that transmitted no lineage must not look like a run that did.
//
// Emit treats an empty URL as "no collector configured" and returns nil, which
// is correct and was reported as success. 113 runs across six catalogs wrote a
// complete OpenLineage document beside every manifest, sent none of it, and
// every one of them said it had worked; the gap was found weeks later by
// reading Marquez rather than by reading a run.
//
// The events still reach disk and the run still succeeds — this is a notice,
// not a failure — but it has to be a notice rather than silence.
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

	// The document is still on disk, which is what makes the replay in that
	// message true rather than a suggestion.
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
