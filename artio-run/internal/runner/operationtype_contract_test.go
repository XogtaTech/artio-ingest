package runner

import (
	"bufio"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

// orchestraOperationTypes is the OperationType enum in the copy of Artio
// Orchestra's evidence_event.avsc that the governance package vendors.
func orchestraOperationTypes(t *testing.T) map[string]bool {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "governance", "testdata", "orchestra", "evidence_event.avsc"))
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
	enum := map[string]bool{}
	for _, field := range schema.Fields {
		if field.Name != "operation_type" {
			continue
		}
		var operationType struct {
			Symbols []string `json:"symbols"`
		}
		if err := json.Unmarshal(field.Type, &operationType); err != nil {
			t.Fatal(err)
		}
		for _, symbol := range operationType.Symbols {
			enum[symbol] = true
		}
	}
	if len(enum) == 0 {
		t.Fatal("the vendored evidence_event.avsc has no OperationType symbols")
	}
	return enum
}

// A run with catalogs_also, end to end: a first run that fails at the mirror
// and a second that replays the batch to every destination and then delivers
// a new one to both. Every event in both bundles and in the live stream must
// carry an operation type in Orchestra's enum, because Orchestra quarantines
// the whole signed bundle over one that is not; and every step the runner
// recorded must be one governance.OperationForStep maps explicitly.
func TestACatalogsAlsoRunEmitsOnlyOrchestraOperationTypes(t *testing.T) {
	enum := orchestraOperationTypes(t)
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const (
		primary = "https://primary.example/catalog"
		mirror  = "https://mirror.example/catalog"
	)
	c := watermarkContract(t, dir, primary, mirror)
	contractPath := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
	t.Setenv("TEST_INGEST_TRACE_OUT", filepath.Join(dir, "ingests"))

	eventsPath := filepath.Join(dir, "events.jsonl")
	options := func(evidence string) Options {
		return Options{
			StateDir: filepath.Join(dir, "state"), BinDir: binDir, Incremental: true,
			Orchestra: &governance.Context{
				TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
				CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
				IdentityAuditHandle: "sha256:identity", ComponentVersion: "0.1.0",
				ContainerImageDigest: "sha256:" + strings.Repeat("0", 64),
				DefinitionVersion:    "git:abc123",
			},
			EvidenceOut: evidence, EventsOut: eventsPath,
		}
	}

	t.Setenv("TEST_BATCH_WATERMARK", "200")
	t.Setenv("TEST_FAIL_CATALOG", mirror)
	first := filepath.Join(dir, "evidence-1.json")
	if err := Run(c, contractPath, options(first)); err == nil {
		t.Fatal("run one succeeded; it was supposed to fail at the mirror")
	}
	t.Setenv("TEST_FAIL_CATALOG", "")
	t.Setenv("TEST_BATCH_WATERMARK", "300")
	second := filepath.Join(dir, "evidence-2.json")
	if err := Run(c, contractPath, options(second)); err != nil {
		t.Fatalf("run two: %v", err)
	}

	steps := map[string]bool{}
	for _, path := range []string{first, second} {
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		var bundle governance.Bundle
		if err := json.Unmarshal(data, &bundle); err != nil {
			t.Fatal(err)
		}
		if len(bundle.EvidenceEvents) == 0 {
			t.Fatalf("%s carries no evidence events", path)
		}
		for _, event := range bundle.EvidenceEvents {
			step := strings.TrimPrefix(event.EventID, bundle.NativeRunID+":")
			steps[step] = true
			checkEvent(t, enum, step, event)
		}
	}
	for _, want := range []string{"ingest:mirrora", "replay:destination", "replay:mirrora"} {
		if !steps[want] {
			t.Errorf("no bundle carries the %s step; recorded %v", want, steps)
		}
	}

	file, err := os.Open(eventsPath)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	lines := 0
	for scanner.Scan() {
		var event governance.EvidenceEvent
		if err := json.Unmarshal(scanner.Bytes(), &event); err != nil {
			t.Fatal(err)
		}
		lines++
		step := strings.TrimPrefix(event.EventID, event.NativeRunID+":")
		step = strings.TrimSuffix(step, ":started")
		if strings.HasPrefix(step, "run:") { // <run>:run:<status>, the run as a whole
			step = "run"
		}
		checkEvent(t, enum, step, event)
	}
	if err := scanner.Err(); err != nil {
		t.Fatal(err)
	}
	if lines == 0 {
		t.Fatal("the live stream is empty")
	}
}

func checkEvent(t *testing.T, enum map[string]bool, step string, event governance.EvidenceEvent) {
	t.Helper()
	if !enum[event.OperationType] {
		t.Errorf("event %s carries operation_type %q, outside Orchestra's enum", event.EventID, event.OperationType)
	}
	want, ok := governance.OperationForStep(step)
	if !ok {
		t.Errorf("step %q (event %s) is not one governance.OperationForStep maps explicitly", step, event.EventID)
	} else if event.OperationType != want {
		t.Errorf("event %s carries %s, want %s", event.EventID, event.OperationType, want)
	}
}
