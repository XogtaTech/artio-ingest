package governance

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// orchestraOperationTypes reads the OperationType enum from the copy of Artio
// Orchestra's evidence_event.avsc in testdata/orchestra, vendored from
// artio-orchestra/schemas/governance/evidence_event.avsc. Orchestra's importer
// builds each event with OperationType(value) and quarantines the whole
// outcome on a value outside it, so this enum is the contract, not a
// restatement of it. Refresh the copy when Orchestra's schema changes.
func orchestraOperationTypes(t *testing.T, avsc string) map[string]bool {
	t.Helper()
	data, err := os.ReadFile(avsc) // #nosec G304 -- test fixture path
	if err != nil {
		t.Fatal(err)
	}
	var schema struct {
		Fields []struct {
			Name string          `json:"name"`
			Type json.RawMessage `json:"type"`
		} `json:"fields"`
	}
	if err := json.Unmarshal(data, &schema); err != nil {
		t.Fatal(err)
	}
	for _, field := range schema.Fields {
		if field.Name != "operation_type" {
			continue
		}
		var enum struct {
			Type    string   `json:"type"`
			Name    string   `json:"name"`
			Symbols []string `json:"symbols"`
		}
		if err := json.Unmarshal(field.Type, &enum); err != nil {
			t.Fatal(err)
		}
		if enum.Type != "enum" || enum.Name != "OperationType" || len(enum.Symbols) == 0 {
			t.Fatalf("operation_type in %s is not the OperationType enum: %s", avsc, field.Type)
		}
		symbols := map[string]bool{}
		for _, symbol := range enum.Symbols {
			symbols[symbol] = true
		}
		return symbols
	}
	t.Fatalf("%s has no operation_type field", avsc)
	return nil
}

func vendoredEvidenceSchema() string {
	return filepath.Join("testdata", "orchestra", "evidence_event.avsc")
}

// Every step name artio-run produces, and the operation each must carry.
// runner.go names them: extract, transfer, ingest, ingest:<catalogs_also
// name>, replay:destination and replay:<catalogs_also name>; live.go adds run.
var everyStepArtioRunProduces = map[string]string{
	"extract":            "EXTRACT",
	"transfer":           "TRANSFER",
	"ingest":             "INGEST",
	"ingest:mirror":      "INGEST",
	"ingest:dr-lake":     "INGEST",
	"replay:destination": "INGEST",
	"replay:mirror":      "INGEST",
	"run":                "INGEST",
}

func TestEveryOperationTypeArtioRunEmitsIsInOrchestrasEnum(t *testing.T) {
	enum := orchestraOperationTypes(t, vendoredEvidenceSchema())
	for _, operation := range []string{OperationExtract, OperationTransfer, OperationIngest} {
		if !enum[operation] {
			t.Errorf("artio-run emits %s, which is not in Orchestra's OperationType enum", operation)
		}
	}

	context := liveContext()
	for step, want := range everyStepArtioRunProduces {
		got, ok := OperationForStep(step)
		if !ok || got != want {
			t.Errorf("OperationForStep(%q) = %q, %v; want %q, true", step, got, ok, want)
		}
		events := []EvidenceEvent{
			EventForStep(context, "run-1", Step{Name: step, ExitCode: 0, CompletedAt: "2026-08-01T10:00:01Z"}),
			EventForStep(context, "run-1", Step{Name: step, ExitCode: 2, CompletedAt: "2026-08-01T10:00:01Z"}),
			StepStarted(context, "run-1", step),
		}
		for _, event := range events {
			if !enum[event.OperationType] {
				t.Errorf("step %q (%s) emits operation_type %q, outside Orchestra's enum",
					step, event.Status, event.OperationType)
			}
		}
	}
	for _, status := range []string{"STARTED", "SUCCEEDED", "FAILED"} {
		event := RunEvent(context, "run-1", status)
		if !enum[event.OperationType] {
			t.Errorf("the run event (%s) emits operation_type %q, outside Orchestra's enum",
				status, event.OperationType)
		}
		if event.EventID != "run-1:run:"+status || event.ComponentName != "artio-run" {
			t.Errorf("the run event lost its identity: event_id %q, component %q",
				event.EventID, event.ComponentName)
		}
	}
}

// A step the mapping does not know is reported as unknown, so the runner's
// tests catch a new step name, and still yields an event Orchestra accepts.
func TestAnUnknownStepIsReportedAndStillValid(t *testing.T) {
	enum := orchestraOperationTypes(t, vendoredEvidenceSchema())
	for _, step := range []string{"load", "ingest:", "replay:", "INGEST", "quality"} {
		if operation, ok := OperationForStep(step); ok {
			t.Errorf("OperationForStep(%q) = %q, known; it is not a step artio-run produces", step, operation)
		}
		event := EventForStep(liveContext(), "run-1", Step{Name: step, CompletedAt: "2026-08-01T10:00:01Z"})
		if !enum[event.OperationType] {
			t.Errorf("unknown step %q emits %q, outside Orchestra's enum", step, event.OperationType)
		}
	}
}

// The bundle of a multi-catalog run: one ingest per catalog, each an INGEST
// event, each still telling which catalog it was by its event and manifest ids.
func TestACatalogsAlsoBundleCarriesOnlyEnumOperationTypes(t *testing.T) {
	enum := orchestraOperationTypes(t, vendoredEvidenceSchema())
	dir := t.TempDir()
	write := func(name string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte("{}\n"), 0o640); err != nil {
			t.Fatal(err)
		}
		return path
	}
	run := Run{
		NativeRunID: "run-1", JobName: "customer", Outcome: "succeeded",
		StartedAt: "2026-08-01T10:00:00Z", CompletedAt: "2026-08-01T10:00:04Z",
		RunManifestPath: write("run.json"),
		Steps: []Step{
			{Name: "extract", CompletedAt: "2026-08-01T10:00:01Z", ManifestPath: write("extract.manifest.json")},
			{Name: "transfer", CompletedAt: "2026-08-01T10:00:02Z"},
			{Name: "ingest", CompletedAt: "2026-08-01T10:00:03Z", ManifestPath: write("ingest.manifest.json")},
			{Name: "ingest:mirror", CompletedAt: "2026-08-01T10:00:04Z", ManifestPath: write("ingest.mirror.manifest.json")},
			{Name: "ingest:dr-lake", ExitCode: 1, CompletedAt: "2026-08-01T10:00:04Z"},
		},
	}
	path := filepath.Join(dir, "evidence.json")
	if err := Write(path, liveContext(), run); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var bundle Bundle
	if err := json.Unmarshal(data, &bundle); err != nil {
		t.Fatal(err)
	}
	if len(bundle.EvidenceEvents) != len(run.Steps) {
		t.Fatalf("got %d events for %d steps", len(bundle.EvidenceEvents), len(run.Steps))
	}
	for i, event := range bundle.EvidenceEvents {
		step := run.Steps[i].Name
		if !enum[event.OperationType] {
			t.Errorf("event %s carries operation_type %q, outside Orchestra's enum", event.EventID, event.OperationType)
		}
		if event.EventID != "run-1:"+step {
			t.Errorf("event for %s has event_id %q", step, event.EventID)
		}
		if strings.HasPrefix(step, "ingest") && (event.OperationType != "INGEST" || event.ComponentName != "artio-load") {
			t.Errorf("event for %s is %s from %s, want INGEST from artio-load",
				step, event.OperationType, event.ComponentName)
		}
	}
	mirror := bundle.EvidenceEvents[3]
	if mirror.NativeManifestArtifactID != "run-1:ingest:mirror-manifest" {
		t.Errorf("the mirror's ingest event names manifest %q", mirror.NativeManifestArtifactID)
	}
	if failed := bundle.EvidenceEvents[4]; failed.Status != "FAILED" || failed.ErrorCategory != "INGEST:DR-LAKE" {
		t.Errorf("the failed mirror ingest is %s/%q, want FAILED naming its catalog", failed.Status, failed.ErrorCategory)
	}
}
