package governance

import (
	"encoding/json"
	"testing"
)

func sampleRun() Run {
	return Run{
		JobName:          "cards-daily",
		OpenLineageRunID: "019535d9-3df7-4a3d-8d2e-95c62f3cbe1a",
		StartedAt:        "2026-08-12T10:00:00Z",
		CompletedAt:      "2026-08-12T10:04:00Z",
		Outcome:          "succeeded",
		Inputs: []LineageDataset{{
			Namespace: "db2://mainframe.internal",
			Name:      "PROD.CARDS",
			Fields: []LineageField{
				{Name: "CARD_NUM", Type: "string"},
				{Name: "SIN", Type: "string"},
				{Name: "BRANCH", Type: "string"},
			},
		}},
		Outputs: []LineageDataset{{
			Namespace: "iceberg://lake",
			Name:      "warehouse.cards",
			Fields: []LineageField{
				{Name: "card_number", Type: "string"},
				{Name: "sin", Type: "string"},
				{Name: "branch", Type: "string"},
			},
			ColumnDerivations: []ColumnDerivation{
				{Output: "card_number", InputField: "CARD_NUM", Mode: ColumnVaultToken},
				{Output: "sin", InputField: "SIN", Mode: ColumnFPE},
				{Output: "branch", InputField: "BRANCH", Mode: ColumnPassthrough},
			},
		}},
	}
}

func TestColumnLineageIsEmittedOnOutputs(t *testing.T) {
	events := openLineageEvents(&Context{TenantID: "t", ProjectID: "p", ComponentVersion: "1.0.0"}, sampleRun())
	if len(events) != 2 {
		t.Fatalf("events = %d, want 2", len(events))
	}
	for _, e := range events {
		if e.Outputs[0].Facets.ColumnLineage == nil {
			t.Fatalf("%s event has no columnLineage facet", e.EventType)
		}
		if e.Inputs[0].Facets.ColumnLineage != nil {
			t.Error("inputs must not carry column lineage; it describes derivation, not arrival")
		}
	}
}

// TestMaskingFlagsTokenizedColumns is the property the evidence pack rests on:
// both tokenization modes report masking, and a passthrough column does not.
// If this ever inverts, a run would claim a cleartext column was protected.
func TestMaskingFlagsTokenizedColumns(t *testing.T) {
	facet := BuildColumnLineage("p", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])
	if facet == nil {
		t.Fatal("no facet built")
	}

	want := map[string]bool{"card_number": true, "sin": true, "branch": false}
	for column, shouldMask := range want {
		mapping, ok := facet.Fields[column]
		if !ok {
			t.Errorf("%s missing from facet", column)
			continue
		}
		got := mapping.InputFields[0].Transformations[0].Masking
		if got != shouldMask {
			t.Errorf("%s masking = %v, want %v", column, got, shouldMask)
		}
	}
}

func TestMaskedColumnsSummary(t *testing.T) {
	facet := BuildColumnLineage("p", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])
	masked := facet.MaskedColumns()
	if len(masked) != 2 {
		t.Fatalf("masked = %v, want card_number and sin", masked)
	}
	seen := map[string]bool{}
	for _, c := range masked {
		seen[c] = true
	}
	if !seen["card_number"] || !seen["sin"] {
		t.Errorf("masked = %v", masked)
	}
	if seen["branch"] {
		t.Error("branch is a passthrough column and must not be reported as masked")
	}
}

// TestTransformationsAlwaysPresent guards a failure that is silent and therefore
// expensive: a consumer requiring `transformations` — Marquez among them — drops
// column lineage that omits it, so the run appears to emit lineage and the UI
// shows nothing.
func TestTransformationsAlwaysPresent(t *testing.T) {
	facet := BuildColumnLineage("p", sampleRun().Outputs[0].ColumnDerivations, sampleRun().Inputs[0])
	for column, mapping := range facet.Fields {
		if len(mapping.InputFields) == 0 {
			t.Errorf("%s has no inputFields", column)
			continue
		}
		for _, in := range mapping.InputFields {
			if len(in.Transformations) == 0 {
				t.Errorf("%s -> %s has an empty transformations array", in.Field, column)
			}
			if in.Transformations[0].Type != TransformationDirect {
				t.Errorf("%s type = %q, want DIRECT", column, in.Transformations[0].Type)
			}
		}
	}
}

// TestWireShape pins the JSON against the published facet schema. The names are
// the contract with every consumer; a Go field rename that silently changed one
// would produce a facet that validates as "unknown" and is dropped.
func TestWireShape(t *testing.T) {
	facet := BuildColumnLineage("producer/1.0.0",
		[]ColumnDerivation{{Output: "card_number", InputField: "CARD_NUM", Mode: ColumnVaultToken}},
		LineageDataset{Namespace: "db2://mainframe.internal", Name: "PROD.CARDS"})

	raw, err := json.Marshal(facet)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}

	if got["_schemaURL"] != OpenLineageColumnLineageFacetURL {
		t.Errorf("_schemaURL = %v", got["_schemaURL"])
	}
	fields, ok := got["fields"].(map[string]any)
	if !ok {
		t.Fatalf("fields is not an object: %T", got["fields"])
	}
	col, ok := fields["card_number"].(map[string]any)
	if !ok {
		t.Fatal("card_number missing")
	}
	ins, ok := col["inputFields"].([]any)
	if !ok || len(ins) != 1 {
		t.Fatalf("inputFields = %v", col["inputFields"])
	}
	in := ins[0].(map[string]any)
	for _, key := range []string{"namespace", "name", "field", "transformations"} {
		if _, ok := in[key]; !ok {
			t.Errorf("inputFields entry missing %q", key)
		}
	}
	tr := in["transformations"].([]any)[0].(map[string]any)
	if tr["type"] != "DIRECT" || tr["subtype"] != "TRANSFORMATION" {
		t.Errorf("transformation = %v", tr)
	}
	if tr["masking"] != true {
		t.Errorf("masking = %v, want true for a vault-token column", tr["masking"])
	}
}

// TestDanglingDerivationsDropped: a derivation missing either end is not emitted.
// A dangling edge in a lineage graph is worse than a missing one, because it
// looks like knowledge.
func TestDanglingDerivationsDropped(t *testing.T) {
	facet := BuildColumnLineage("p", []ColumnDerivation{
		{Output: "good", InputField: "SRC", Mode: ColumnPassthrough},
		{Output: "", InputField: "SRC", Mode: ColumnPassthrough},
		{Output: "no_input", InputField: "", Mode: ColumnVaultToken},
	}, LineageDataset{Namespace: "ns", Name: "ds"})

	if len(facet.Fields) != 1 {
		t.Fatalf("fields = %d, want only the complete derivation", len(facet.Fields))
	}
	if _, ok := facet.Fields["good"]; !ok {
		t.Error("the complete derivation was dropped")
	}
}

func TestNoDerivationsMeansNoFacet(t *testing.T) {
	if BuildColumnLineage("p", nil, LineageDataset{}) != nil {
		t.Error("an empty facet asserts 'no column lineage', which is a different claim from 'not computed'")
	}
}
