package runner

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-secrets"
)

type vaultFake struct{ current, previous string }

func (v vaultFake) Resolve(_ context.Context, ref secrets.Ref) (secrets.Secret, error) {
	if ref.Path != "secret/data/claims/db" || ref.Key != "dsn" {
		return secrets.Secret{}, secrets.ErrNotFound
	}
	return secrets.Secret{Value: v.current, Previous: v.previous, Version: "2", PreviousVersion: "1"}, nil
}

// A dsn_ref that names a backend resolves through the run's resolver, and
// the extract receives both the current credential and the one before the
// last rotation — in its environment, never on its command line.
func TestABackendReferenceReachesTheExtractWithItsPreviousVersion(t *testing.T) {
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	os.MkdirAll(binDir, 0o755)
	installFakeTools(t, binDir) // artio-load answers the catalog preflight
	envOut := filepath.Join(tempDir, "extract.env")
	os.WriteFile(filepath.Join(binDir, "artio-extract"), []byte("#!/bin/sh\nenv > "+envOut+"\nexit 7\n"), 0o750)
	inputPath := filepath.Join(tempDir, "input.parquet")
	os.WriteFile(inputPath, []byte("parquet"), 0o640)
	c := testContract(contract.FlowExtractIngest, inputPath)
	c.Source.DSNRef = "vault:secret/data/claims/db#dsn"
	contractPath := filepath.Join(tempDir, "contract.yaml")
	os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640)
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "")

	r := secrets.New(map[string]secrets.Backend{"vault": vaultFake{
		current: "postgres://app:new@db/claims", previous: "postgres://app:old@db/claims"}})
	err := Run(c, contractPath, Options{
		StateDir: filepath.Join(tempDir, "state"), BinDir: binDir, Secrets: r,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err == nil || !strings.Contains(err.Error(), "step extract") {
		t.Fatalf("expected the fake extract's exit 7 to fail the run; got %v", err)
	}
	seen, _ := os.ReadFile(envOut)
	env := string(seen)
	if !strings.Contains(env, "PARQ_DSN=postgres://app:new@db/claims\n") {
		t.Fatalf("current DSN not in the extract's env:\n%s", env)
	}
	if !strings.Contains(env, "PARQ_DSN_PREVIOUS=postgres://app:old@db/claims\n") {
		t.Fatalf("previous DSN not in the extract's env:\n%s", env)
	}
	// And never on the command line, which the run manifest records.
	manifests, _ := filepath.Glob(filepath.Join(tempDir, "state", c.Name, "runs", "*", "run.manifest.json"))
	for _, m := range manifests {
		b, _ := os.ReadFile(m)
		if strings.Contains(string(b), "app:new") || strings.Contains(string(b), "app:old") {
			t.Fatalf("a credential reached the run manifest: %s", m)
		}
	}
}
