package governance

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWriteEmitsOpenLineageFailure(t *testing.T) {
	dir := t.TempDir()
	runManifestPath := filepath.Join(dir, "run.json")
	if err := os.WriteFile(runManifestPath, []byte("{}\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	bundlePath := filepath.Join(dir, "evidence.json")
	context := &Context{
		TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
		CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
		IdentityAuditHandle: "sha256:identity", ComponentVersion: "0.1.0", ContainerImageDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
		DefinitionVersion: "git:abc123",
	}
	run := Run{
		NativeRunID: "snook-run-native", OpenLineageRunID: "019535d9-3df7-4a3d-8d2e-95c62f3cbe1a",
		JobName: "customer", Outcome: "failed",
		StartedAt: "2026-08-01T10:00:00Z", CompletedAt: "2026-08-01T10:00:01Z",
		RunManifestPath: runManifestPath,
		Inputs: []LineageDataset{{
			Namespace: "db2://prod", Name: "APP.CUSTOMER",
			Fields: []LineageField{{Name: "CUSTOMER_ID", Type: "bigint"}},
		}},
		Outputs: []LineageDataset{{
			Namespace: "https://catalog.example", Name: "raw.customer",
			Fields: []LineageField{{Name: "CUSTOMER_ID", Type: "bigint"}},
		}},
	}
	if err := Write(bundlePath, context, run); err != nil {
		t.Fatal(err)
	}

	data, err := os.ReadFile(bundlePath)
	if err != nil {
		t.Fatal(err)
	}
	var bundle Bundle
	if err := json.Unmarshal(data, &bundle); err != nil {
		t.Fatal(err)
	}
	if len(bundle.OpenLineageEvents) != 2 {
		t.Fatalf("OpenLineage events = %d, want 2", len(bundle.OpenLineageEvents))
	}
	start, failed := bundle.OpenLineageEvents[0], bundle.OpenLineageEvents[1]
	if start.EventType != "START" || failed.EventType != "FAIL" {
		t.Fatalf("event types = %s, %s", start.EventType, failed.EventType)
	}
	if start.Run.RunID != failed.Run.RunID || failed.Run.RunID != run.OpenLineageRunID {
		t.Fatalf("run IDs = %q, %q", start.Run.RunID, failed.Run.RunID)
	}
	if len(bundle.DatasetVersions) != 0 {
		t.Fatalf("failed run produced %d dataset versions", len(bundle.DatasetVersions))
	}
	if failed.Outputs[0].Facets.Schema.SchemaURL != OpenLineageSchemaFacetURL {
		t.Fatalf("schema facet URL = %q", failed.Outputs[0].Facets.Schema.SchemaURL)
	}
}

func TestContextRefusesComponentVersionThatIsNotAURIPath(t *testing.T) {
	c := &Context{
		TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
		CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
		IdentityAuditHandle: "sha256:identity", DefinitionVersion: "git:abc123",
		ContainerImageDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
		ComponentVersion:     "snook-run/0.1.0 (host binary; digest is the binary's sha256)",
	}
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "component_version") {
		t.Fatalf("expected a component_version error, got %v", err)
	}
	c.ComponentVersion = "snook-run/0.1.0"
	if err := c.Validate(); err != nil {
		t.Fatalf("a plain version must validate: %v", err)
	}
}
