package governance

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The bundle this writes must satisfy Artio Orchestra's validator, checked by running
// Artio Orchestra's own function rather than a restatement of it.
//
// The two repositories agreed on this format without ever being run against
// each other, and they did not quite agree: Artio Orchestra requires every evidence event
// to carry container_image_digest as sha256 and 64 hex characters, writes that
// value into the context it hands over, and this side neither read it nor
// emitted it. Every bundle would have been rejected at collection, after the
// run had already done its work.
//
// So the check is here, and it fails when Artio Orchestra changes its rules rather than
// when someone forgets to mirror a change.
func TestTheBundleSatisfiesArtioOrchestrasOwnValidator(t *testing.T) {
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 is not available")
	}
	governancePath := artioOrchestraGovernanceSource(t)
	if governancePath == "" {
		t.Skip("the Artio Orchestra source is not beside this checkout; set ARTIO_ORCHESTRA_SRC")
	}

	dir := t.TempDir()
	runManifestPath := filepath.Join(dir, "run.json")
	if err := os.WriteFile(runManifestPath, []byte("{}\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	bundlePath := filepath.Join(dir, "evidence.json")

	context := &Context{
		TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
		CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
		IdentityAuditHandle: "svc-artio-run", ComponentVersion: "0.1.0",
		ContainerImageDigest: "sha256:" + strings.Repeat("ab", 32),
		DefinitionVersion:    "git:abc123",
		ScheduleInstanceID:   "schedule-1", AttemptID: "attempt-1", AttemptNumber: 1,
	}
	if err := context.Validate(); err != nil {
		t.Fatal(err)
	}
	run := Run{
		NativeRunID: "artio-run-native", OpenLineageRunID: "019535d9-3df7-4a3d-8d2e-95c62f3cbe1a",
		JobName: "customer", Outcome: "succeeded",
		StartedAt: "2026-08-01T10:00:00Z", CompletedAt: "2026-08-01T10:00:01Z",
		RunManifestPath: runManifestPath,
		Steps: []Step{
			{Name: "extract", ExitCode: 0, CompletedAt: "2026-08-01T10:00:01Z"},
			{Name: "ingest", ExitCode: 0, CompletedAt: "2026-08-01T10:00:01Z"},
		},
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

	script := filepath.Join("testdata", "validate_with_artio_orchestra.py")
	out, err := exec.Command(python, script, bundlePath, governancePath).CombinedOutput()
	if err != nil {
		t.Fatalf("Artio Orchestra rejected the bundle this writes:\n%s", out)
	}
	t.Logf("CONTRACT %s", strings.TrimSpace(string(out)))
}

// artioOrchestraGovernanceSource finds Artio Orchestra's governance module, which lives in a
// sibling repository rather than here: the two are separate products and this
// check is a courtesy between them, so it skips rather than fails when the
// source is absent.
func artioOrchestraGovernanceSource(t *testing.T) string {
	t.Helper()
	candidates := []string{
		os.Getenv("ARTIO_ORCHESTRA_SRC"),
		filepath.Join("..", "..", "..", "..", "artio-orchestra", "agent", "src", "artio_orchestra_agent", "governance.py"),
	}
	for _, candidate := range candidates {
		if candidate == "" {
			continue
		}
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
	}
	return ""
}

// And the check has teeth: a bundle whose events lack the digest is rejected.
// Without this, the test above would pass for a validator that examined
// nothing, which is the failure mode of every contract test that is only ever
// run against a good input.
func TestArtioOrchestraRejectsABundleMissingTheImageDigest(t *testing.T) {
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Skip("python3 is not available")
	}
	governancePath := artioOrchestraGovernanceSource(t)
	if governancePath == "" {
		t.Skip("the Artio Orchestra source is not beside this checkout; set ARTIO_ORCHESTRA_SRC")
	}

	bundle := `{"schema_version":"1.1.0","project_id":"p","dataset_id":"d",` +
		`"native_run_id":"r","artifacts":[],"dataset_versions":[],` +
		`"openlineage_events":[],"evidence_events":[{"event_id":"e"}]}`
	path := filepath.Join(t.TempDir(), "evidence.json")
	if err := os.WriteFile(path, []byte(bundle), 0o600); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join("testdata", "validate_with_artio_orchestra.py")
	out, err := exec.Command(python, script, path, governancePath).CombinedOutput()
	if err == nil {
		t.Fatal("Artio Orchestra accepted an event with no container_image_digest; the check is not checking")
	}
	if !strings.Contains(string(out), "container_image_digest") {
		t.Errorf("rejected for the wrong reason:\n%s", out)
	}
}
