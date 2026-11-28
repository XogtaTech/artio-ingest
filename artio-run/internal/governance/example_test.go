package governance

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// TestWriteExampleBundle regenerates testdata/example-bundle.json, which
// deploy/marquez/ ships as the worked example and which the replay script's jq
// is developed against.
//
// It is a test rather than a generator so it cannot drift: if the emitted shape
// changes and the checked-in example is not regenerated, this fails.
func TestWriteExampleBundle(t *testing.T) {
	context := &Context{
		TenantID: "acme", ProjectID: "cards", DatasetID: "warehouse.cards",
		CorrelationID: "c-0001", EnvironmentID: "dev",
		IdentityAuditHandle: "svc-artio-run", ComponentVersion: "1.0.0", ContainerImageDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
		DefinitionVersion: "1",
	}
	if err := context.Validate(); err != nil {
		t.Fatal(err)
	}

	bundle := Bundle{
		SchemaVersion:     BundleSchemaVersion,
		ProjectID:         context.ProjectID,
		DatasetID:         context.DatasetID,
		NativeRunID:       "artio-run-0001",
		OpenLineageEvents: openLineageEvents(context, sampleRun()),
	}

	data, err := json.MarshalIndent(bundle, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	data = append(data, '\n')

	path := filepath.Join("testdata", "example-bundle.json")
	existing, err := os.ReadFile(path)
	if err == nil && string(existing) == string(data) {
		return // unchanged
	}

	if err := os.MkdirAll("testdata", 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	if err == nil {
		t.Errorf("%s was stale and has been regenerated — commit it", path)
	}
}
