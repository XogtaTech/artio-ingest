package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

const testFPEKey = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

func fpeKeyFile(t *testing.T) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "fpe-key")
	if err := os.WriteFile(p, []byte(testFPEKey+"\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	return p
}

const encryptSpec = `[{"name":"member_email","class":"pii","mode":"fpe"}]`

// The stage's secrets come from their _FILE form by default; the plain
// variable is refused unless the operator opted in.
func TestStageSecretsComeFromFiles(t *testing.T) {
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	t.Setenv(FPEKeyEnv, testFPEKey)
	_, err := buildStage(encryptSpec, "claims", 1, 1, 1, 0)
	if !errors.Is(err, secretenv.ErrEnvRefused) || !strings.Contains(err.Error(), "ARTIO_FPE_KEY_FILE") {
		t.Fatalf("default: err = %v, want a refusal naming ARTIO_FPE_KEY_FILE", err)
	}

	t.Setenv(secretenv.AllowEnvVar, "1")
	if _, err := buildStage(encryptSpec, "claims", 1, 1, 1, 0); err != nil {
		t.Fatalf("opted in: %v", err)
	}

	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(FPEKeyEnv, "")
	t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))
	if _, err := buildStage(encryptSpec, "claims", 1, 1, 1, 0); err != nil {
		t.Fatalf("file: %v", err)
	}
}
