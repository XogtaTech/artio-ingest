package governance

import (
	"encoding/json"
	"testing"
)

func facetsFor(t *testing.T, run Run) (start, terminal OpenLineageRunEvent) {
	t.Helper()
	events := openLineageEvents(&Context{
		TenantID: "acme", ProjectID: "cards", ComponentVersion: "1.0.0",
	}, run)
	if len(events) != 2 {
		t.Fatalf("events = %d, want 2", len(events))
	}
	return events[0], events[1]
}

// TestLineageDigestIsStableAcrossRuns is the property the whole
// emit-once-bind-always design rests on: an unmodified contract must produce the
// same digest every run. If it drifted — on a timestamp, a producer version, a
// map ordering — every run would look like a contract change and the signal
// would be worthless.
func TestLineageDigestIsStableAcrossRuns(t *testing.T) {
	a := BuildColumnLineage("producer/1.0.0", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])
	b := BuildColumnLineage("producer/9.9.9", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])

	if a.Digest() == "" {
		t.Fatal("empty digest")
	}
	if a.Digest() != b.Digest() {
		t.Error("digest changed with the producer version; an unmodified contract would look modified on every release")
	}
}

// TestLineageDigestChangesWithTheContract is the other half: if the columns or
// their modes change, the digest must change, or a silent re-tokenisation would
// pass unnoticed.
func TestLineageDigestChangesWithTheContract(t *testing.T) {
	base := BuildColumnLineage("p", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])

	// Same columns, but the card column is no longer vault-tokenized.
	weakened := BuildColumnLineage("p", []ColumnDerivation{
		{Output: "card_number", InputField: "CARD_NUM", Mode: ColumnFPE},
		{Output: "sin", InputField: "SIN", Mode: ColumnFPE},
		{Output: "branch", InputField: "BRANCH", Mode: ColumnPassthrough},
	}, sampleRun().Inputs[0])

	if base.Digest() == weakened.Digest() {
		t.Error("downgrading a column from vault-token to fpe left the digest unchanged")
	}

	// A column silently stopping being masked at all.
	dropped := BuildColumnLineage("p", []ColumnDerivation{
		{Output: "card_number", InputField: "CARD_NUM", Mode: ColumnPassthrough},
	}, sampleRun().Inputs[0])
	if base.Digest() == dropped.Digest() {
		t.Error("dropping tokenization entirely left the digest unchanged")
	}
}

func TestArtioLineageFacetBindsRunToContract(t *testing.T) {
	run := sampleRun()
	run.SchemaFingerprint = "fp-abc123"
	_, terminal := facetsFor(t, run)

	raw, ok := terminal.Run.Facets["artioLineage"]
	if !ok {
		t.Fatal("no artioLineage run facet")
	}
	var facet ArtioLineageRunFacet
	if err := json.Unmarshal(raw, &facet); err != nil {
		t.Fatal(err)
	}
	if facet.ContractFingerprint != "fp-abc123" {
		t.Errorf("contractFingerprint = %q", facet.ContractFingerprint)
	}
	if facet.ColumnLineageDigest == "" {
		t.Error("no digest; the run is not bound to its lineage")
	}
	if facet.DerivedFrom != "contract" {
		t.Errorf("derivedFrom = %q, want contract", facet.DerivedFrom)
	}
	if len(facet.MaskedColumns) != 2 {
		t.Errorf("maskedColumns = %v, want card_number and sin", facet.MaskedColumns)
	}
}

// TestErrorMessageOnlyOnFailure: a START event cannot carry a failure reason,
// and a successful run must not either.
func TestErrorMessageOnlyOnFailure(t *testing.T) {
	failing := sampleRun()
	failing.Outcome = "failed"
	failing.Steps = []Step{
		{Name: "extract", ExitCode: 0},
		{Name: "tokenize", ExitCode: 3},
	}

	start, terminal := facetsFor(t, failing)
	if terminal.EventType != "FAIL" {
		t.Fatalf("terminal event = %s", terminal.EventType)
	}
	if _, ok := start.Run.Facets["errorMessage"]; ok {
		t.Error("START carried an errorMessage for something that had not happened yet")
	}

	raw, ok := terminal.Run.Facets["errorMessage"]
	if !ok {
		t.Fatal("FAIL has no errorMessage; the UI would show a red badge and no reason")
	}
	var msg map[string]string
	if err := json.Unmarshal(raw, &msg); err != nil {
		t.Fatal(err)
	}
	if msg["message"] == "" {
		t.Error("empty message")
	}

	succeeding := sampleRun()
	_, ok2 := func() (OpenLineageRunEvent, bool) {
		_, term := facetsFor(t, succeeding)
		_, has := term.Run.Facets["errorMessage"]
		return term, has
	}()
	if ok2 {
		t.Error("a successful run carried an errorMessage")
	}
}

func TestParentRunFacetLinksToOrchestrator(t *testing.T) {
	run := sampleRun()
	run.Parent = &ParentRun{
		RunID: "af-run-77", JobNamespace: "airflow://scheduler", JobName: "cards_daily",
	}
	_, terminal := facetsFor(t, run)

	raw, ok := terminal.Run.Facets["parent"]
	if !ok {
		t.Fatal("no parent facet; the run floats unattached in the UI")
	}
	var parent map[string]any
	if err := json.Unmarshal(raw, &parent); err != nil {
		t.Fatal(err)
	}
	if parent["run"].(map[string]any)["runId"] != "af-run-77" {
		t.Errorf("parent run = %v", parent["run"])
	}

	// Absent parent must omit the facet rather than emit an empty one.
	plain := sampleRun()
	_, t2 := facetsFor(t, plain)
	if _, ok := t2.Run.Facets["parent"]; ok {
		t.Error("emitted a parent facet with no parent")
	}
}

func TestNominalTimeAndDocumentation(t *testing.T) {
	run := sampleRun()
	run.JobDescription = "Daily card ingest from DB2 to Iceberg"
	_, terminal := facetsFor(t, run)

	if _, ok := terminal.Run.Facets["nominalTime"]; !ok {
		t.Error("no nominalTime facet")
	}
	raw, ok := terminal.Job.Facets["documentation"]
	if !ok {
		t.Fatal("no documentation job facet")
	}
	var doc map[string]string
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	if doc["description"] != run.JobDescription {
		t.Errorf("description = %q", doc["description"])
	}
}

func TestNominalWindowIsTheBusinessDayWhenTheRunHasOne(t *testing.T) {
	start, end, ok := businessDayWindow("2026-09-08")
	if !ok || start != "2026-09-08T00:00:00Z" || end != "2026-09-09T00:00:00Z" {
		t.Fatalf("%s %s %v", start, end, ok)
	}
	if _, _, ok := businessDayWindow(""); ok {
		t.Fatal("no business date, no window")
	}
	if _, _, ok := businessDayWindow("today"); ok {
		t.Fatal("a non-date is not a window")
	}
}
