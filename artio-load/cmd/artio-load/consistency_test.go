package main

import (
	"testing"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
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

// The loader has to put the watermark on the commit, from the input manifest.
//
// Same reasoning as the business date: ice.LatestWatermark reading it back
// proves nothing about whether anything writes it.
func TestTheCommitCarriesTheWatermark(t *testing.T) {
	im := &ingestManifest{InputSHA256: "sha256:in"}
	if p := im.batchProps(); p[ice.WatermarkColumnProp] != "" {
		t.Errorf("a load with no watermark wrote %q", p[ice.WatermarkColumnProp])
	}

	im.WatermarkColumn = "updated_at"
	im.WatermarkValue = "2026-09-08T23:14:02Z"
	p := im.batchProps()
	if p[ice.WatermarkColumnProp] != "updated_at" || p[ice.WatermarkValueProp] != "2026-09-08T23:14:02Z" {
		t.Errorf("watermark on the commit = %q/%q", p[ice.WatermarkColumnProp], p[ice.WatermarkValueProp])
	}
}

// And it has to come off the input manifest, which is where the extract
// recorded how far it read.
func TestTheWatermarkIsTakenFromTheInputManifest(t *testing.T) {
	m := &inmanifest.Manifest{}
	if watermarkColumn(m) != "" || watermarkValue(m) != "" {
		t.Error("a manifest with no watermark yielded one")
	}
	m.Watermark = &struct {
		Column string `json:"column"`
		Value  string `json:"value"`
	}{Column: "updated_at", Value: "2026-09-08"}
	if watermarkColumn(m) != "updated_at" || watermarkValue(m) != "2026-09-08" {
		t.Errorf("watermark = %q/%q, want updated_at/2026-09-08", watermarkColumn(m), watermarkValue(m))
	}
}
