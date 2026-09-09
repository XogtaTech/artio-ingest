package main

import (
	"testing"

	"github.com/XogtaTech/snook-load/internal/ice"
)

// The loader has to put the consumer's facts on the commit.
//
// ice.LatestBusinessDate reads them back, and a test of that alone passes
// whether or not anything writes them — which is what happened: removing the
// business date from batchProps left every ice-level test green, because they
// set the properties by hand. This asks the loader.
func TestTheCommitCarriesWhatAConsumerReads(t *testing.T) {
	im := &ingestManifest{InputSHA256: "sha256:in", BatchKey: "sha256:batch"}

	// Nothing claimed when nothing is known: a load told no day says no day,
	// rather than putting an empty string on the table for a reader to puzzle
	// over.
	if p := im.batchProps(); p[ice.BusinessDateProp] != "" || p[ice.DayCompleteProp] != "" {
		t.Errorf("a load with no business date wrote %q/%q", p[ice.BusinessDateProp], p[ice.DayCompleteProp])
	}

	im.BusinessDate = "2026-09-08"
	p := im.batchProps()
	if p[ice.BusinessDateProp] != "2026-09-08" {
		t.Errorf("business date on the commit = %q, want 2026-09-08", p[ice.BusinessDateProp])
	}
	if p[ice.DayCompleteProp] != "" {
		t.Errorf("an append claimed completeness: %q", p[ice.DayCompleteProp])
	}
	// And the guard keys are still there: the consumer's facts are additions,
	// not replacements.
	if p[ice.InputManifestProp] != "sha256:in" || p[ice.BatchKeyProp] != "sha256:batch" {
		t.Errorf("the replay keys were lost: %+v", p)
	}

	im.DayComplete = true
	if p := im.batchProps(); p[ice.DayCompleteProp] != "true" {
		t.Errorf("a snapshot load did not mark the day complete: %q", p[ice.DayCompleteProp])
	}
}
