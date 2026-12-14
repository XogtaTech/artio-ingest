package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

func s3Config() *config.Config {
	cfg := config.DefaultConfig()
	cfg.Provider = provider.S3Compat
	cfg.AuthMethod = provider.AuthMethod("access_key")
	return cfg
}

// --bypass-vault reads its secrets through secretenv: the plain variable is
// refused by default, accepted under the opt-in, and NAME_FILE is read always.
func TestBypassVaultSecretsComeFromFiles(t *testing.T) {
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	t.Setenv("AWS_ACCESS_KEY_ID", "AKIDEXAMPLE")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "plain-secret")
	t.Cleanup(func() { _ = secretenv.Configure(false, false) })

	if err := secretenv.Configure(false, false); err != nil {
		t.Fatal(err)
	}
	_, err := bypassVaultCreds(s3Config())
	if !errors.Is(err, secretenv.ErrEnvRefused) || !strings.Contains(err.Error(), "AWS_SECRET_ACCESS_KEY_FILE") {
		t.Fatalf("default: err = %v, want a refusal naming AWS_SECRET_ACCESS_KEY_FILE", err)
	}

	if err := secretenv.Configure(true, false); err != nil {
		t.Fatal(err)
	}
	creds, err := bypassVaultCreds(s3Config())
	if err != nil || string(creds.SecretAccessKey) != "plain-secret" {
		t.Fatalf("opted in: %v", err)
	}

	t.Setenv("AWS_SECRET_ACCESS_KEY", "")
	p := filepath.Join(t.TempDir(), "secret")
	if err := os.WriteFile(p, []byte("file-secret\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AWS_SECRET_ACCESS_KEY_FILE", p)
	if err := secretenv.Configure(false, false); err != nil {
		t.Fatal(err)
	}
	creds, err = bypassVaultCreds(s3Config())
	if err != nil || string(creds.SecretAccessKey) != "file-secret" || string(creds.AccessKeyID) != "AKIDEXAMPLE" {
		t.Fatalf("file: %v", err)
	}
}
