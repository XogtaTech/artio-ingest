package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// The egress refusal has to land before anything is read or written: no run
// directory, no extract, no mirror. These run the real Run with fake tools
// and a source holding a recognisable value, and check both that the refusal
// happens first and that the value never reaches it.

const clearValue = "4111111111111111"

func egressRun(t *testing.T, egress contract.EgressPolicy) (stateDir string, err error) {
	t.Helper()
	t.Setenv(contract.EgressEnv, "")
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	inputPath := filepath.Join(tempDir, "input.csv")
	if err := os.WriteFile(inputPath, []byte("CUSTOMER_ID\n"+clearValue+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	c := testContract(contract.FlowDirectIngest, inputPath)
	c.Destination.Egress = egress
	c.Tokenization = &contract.Tokenization{
		Vault: "vault-prod", FailPolicy: "closed",
		Columns: []contract.TokenColumn{{
			Name: "CUSTOMER_ID", Class: contract.ClassPCI, Mode: contract.ModeNone,
			Descoping: "none", UnprotectedReason: "legacy feed",
			AcknowledgedBy: "data-owner", AcknowledgedAt: "2026-08-12T09:00:00Z",
		}},
	}
	contractPath := filepath.Join(tempDir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	stateDir = filepath.Join(tempDir, "state")
	return stateDir, Run(c, contractPath, Options{StateDir: stateDir, BinDir: binDir})
}

func TestProtectedDestinationRefusesBeforeAnythingIsWritten(t *testing.T) {
	// An s3:// landing prefix with nothing stated: protected by default.
	stateDir, err := egressRun(t, "")
	if err == nil {
		t.Fatal("a protected destination ran a column carried in the clear")
	}
	msg := err.Error()
	for _, want := range []string{`"CUSTOMER_ID"`, "egress policy protected"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal does not name %s: %v", want, msg)
		}
	}
	if strings.Contains(msg, clearValue) {
		t.Fatalf("refusal carries the column's value: %v", msg)
	}
	if _, statErr := os.Stat(stateDir); !os.IsNotExist(statErr) {
		t.Fatalf("the run got as far as creating state (%v); the refusal must come first", statErr)
	}
}

func TestPermittedDestinationIsNotRefusedForEgress(t *testing.T) {
	stateDir, err := egressRun(t, contract.EgressPermitted)
	if err != nil && strings.Contains(err.Error(), "egress policy") {
		t.Fatalf("a permitted destination was refused for egress: %v", err)
	}
	if _, statErr := os.Stat(stateDir); statErr != nil {
		t.Fatalf("a permitted run never started: %v", statErr)
	}
}
