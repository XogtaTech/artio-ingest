package unity

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// The tests in this package that are about configuration shape put the token
// and client secret in plain variables; they opt in to that, as an operator
// would with ARTIO_ALLOW_ENV_SECRETS=1. TestUnitySecretsComeFromFiles below is
// the default.
func TestMain(m *testing.M) {
	os.Setenv(secretenv.AllowEnvVar, "1")
	os.Exit(m.Run())
}

func TestUnitySecretsComeFromFiles(t *testing.T) {
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv("ARTIO_UNITY_HOST", "https://w.cloud.databricks.com")
	t.Setenv("ARTIO_UNITY_TOKEN", "dapi-plain")

	_, _, err := ConfigFromEnv()
	if !errors.Is(err, secretenv.ErrEnvRefused) ||
		!strings.Contains(err.Error(), "ARTIO_UNITY_TOKEN_FILE") ||
		!strings.Contains(err.Error(), "-allow-env-secrets") {
		t.Fatalf("default: err = %v, want a refusal naming ARTIO_UNITY_TOKEN_FILE and the opt-in", err)
	}

	t.Setenv("ARTIO_UNITY_TOKEN", "")
	p := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(p, []byte("dapi-file\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_UNITY_TOKEN_FILE", p)
	cfg, configured, err := ConfigFromEnv()
	if err != nil || !configured || cfg.Token != "dapi-file" {
		t.Fatalf("file: configured=%v err=%v", configured, err)
	}
}
