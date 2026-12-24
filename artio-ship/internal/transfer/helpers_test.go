package transfer_test

// helpers_test.go — shared test utilities for the transfer package tests.
// All test files are in package transfer_test so these are visible to all.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/transfer"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// ── Config helpers ────────────────────────────────────────────────────────────

func newBaseConfig(t *testing.T) *config.Config {
	t.Helper()
	cfg := config.DefaultConfig()
	cfg.JobID = "test-job"
	cfg.LogDir = t.TempDir()
	cfg.Bucket = "myaccount/raw" // Azure: account/container
	cfg.DestPath = "/landing"
	cfg.Source = t.TempDir()
	cfg.BackendBin = "azcopy"
	cfg.LogLevel = "ERROR"
	cfg.VaultAddr = "https://vault.internal:8200"
	cfg.VaultSecretPath = "secret/data/adls/test"
	cfg.CheckMD5 = "FailIfDifferent"
	cfg.PutMD5 = true
	cfg.IncludePattern = "*.parquet"
	return cfg
}

// ── Logger helper ─────────────────────────────────────────────────────────────

func newTestLogger(t *testing.T) *logging.Logger {
	t.Helper()
	log, err := logging.New("ERROR", "test", "")
	if err != nil {
		t.Fatalf("logger: %v", err)
	}
	return log
}

// ── Credential helpers ────────────────────────────────────────────────────────

func sasCreds() *vault.Credentials {
	return &vault.Credentials{
		Type:     vault.CredSAS,
		SASToken: []byte("?sv=MOCK_SAS"),
	}
}

func spCreds() *vault.Credentials {
	return &vault.Credentials{
		Type:           vault.CredServicePrincipal,
		SPTenantID:     []byte("mock-tenant"),
		SPClientID:     []byte("mock-client"),
		SPClientSecret: []byte("mock-secret"),
	}
}

// ── Copy result helpers ───────────────────────────────────────────────────────

func successCopyResult() *transfer.CopyResult {
	return &transfer.CopyResult{
		ExitCode:         0,
		BytesTransferred: 4_194_304,
		FilesTransferred: 3,
		FinalJobStatus:   "Completed",
	}
}

// ── Checksum helpers ──────────────────────────────────────────────────────────

func localChecksumSummary(t *testing.T) *transfer.ChecksumSummary {
	t.Helper()
	dir := t.TempDir()
	mustWriteFile(t, filepath.Join(dir, "part-00000.parquet"), []byte("data1"))
	mustWriteFile(t, filepath.Join(dir, "part-00001.parquet"), []byte("data2"))
	s, err := transfer.Compute(dir, nil)
	if err != nil {
		t.Fatalf("Compute checksums: %v", err)
	}
	return s
}

// ── Manifest helpers ──────────────────────────────────────────────────────────

func tempManifestResult(t *testing.T) *transfer.ManifestResult {
	t.Helper()
	path := filepath.Join(t.TempDir(), "manifest_test.json")
	mustWriteFile(t, path, []byte(`{"status":"SUCCESS","trigger_ready":true}`))
	return &transfer.ManifestResult{
		Path:   path,
		SHA256: strings.Repeat("a", 64),
	}
}

// ── File helpers ──────────────────────────────────────────────────────────────

func mustWriteFile(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatalf("write file %s: %v", path, err)
	}
}
