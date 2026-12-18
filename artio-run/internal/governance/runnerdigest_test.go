package governance

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func runnerFile(t *testing.T, body string) (string, string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "artio-run")
	if err := os.WriteFile(path, []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte(body))
	return path, "sha256:" + hex.EncodeToString(sum[:])
}

func TestVerifyRunnerAcceptsTheRegisteredBuild(t *testing.T) {
	path, digest := runnerFile(t, "build one")
	if err := (&Context{RunnerDigest: digest}).VerifyRunner(path); err != nil {
		t.Fatalf("the registered build was refused: %v", err)
	}
}

func TestVerifyRunnerRefusesAnotherBuild(t *testing.T) {
	_, registered := runnerFile(t, "build one")
	other, actual := runnerFile(t, "build two")
	err := (&Context{RunnerDigest: registered}).VerifyRunner(other)
	if err == nil {
		t.Fatal("a different build was accepted")
	}
	for _, want := range []string{registered, actual, "refusing to run"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q does not name %q", err, want)
		}
	}
}

func TestVerifyRunnerWithoutAPinIsUnchecked(t *testing.T) {
	if err := (&Context{}).VerifyRunner(filepath.Join(t.TempDir(), "absent")); err != nil {
		t.Fatalf("a context with no runner_digest was checked: %v", err)
	}
}

func TestValidateRefusesAMalformedRunnerDigest(t *testing.T) {
	_, digest := runnerFile(t, "x")
	c := Context{
		TenantID: "t", ProjectID: "p", DatasetID: "d", CorrelationID: "c", EnvironmentID: "e",
		IdentityAuditHandle: "i", ComponentVersion: "artio-run/1.0.0", DefinitionVersion: "d/1",
		ContainerImageDigest: digest, RunnerDigest: "sha256:nothex",
	}
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "runner_digest") {
		t.Fatalf("malformed runner_digest: got %v", err)
	}
	c.RunnerDigest = digest
	if err := c.Validate(); err != nil {
		t.Fatalf("well-formed runner_digest refused: %v", err)
	}
}
