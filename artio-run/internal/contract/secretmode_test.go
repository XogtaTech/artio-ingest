package contract

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// These tests put a contract's env:NAME credentials in plain variables with
// t.Setenv, which is what they are about least. Secrets come from NAME_FILE by
// default (artio-secrets/secretenv, tested there and in
// TestAnEnvReferenceIsRefusedByDefault); the tests here opt in, as an operator
// would with ARTIO_ALLOW_ENV_SECRETS=1, so each can stay about what it tests.
func TestMain(m *testing.M) {
	os.Setenv("ARTIO_ALLOW_ENV_SECRETS", "1")
	os.Exit(m.Run())
}

// The default without the opt-in: a contract's env:NAME supplied as the plain
// variable is refused, naming NAME_FILE and the opt-in; NAME_FILE is read.
func TestAnEnvReferenceIsRefusedByDefault(t *testing.T) {
	t.Setenv("ARTIO_ALLOW_ENV_SECRETS", "")
	SetResolver(nil)
	t.Cleanup(func() { SetResolver(nil) })
	t.Setenv("STRICT_TEST_DSN", "postgres://u:pw@db/x")
	_, err := ResolveSecret(context.Background(), "env:STRICT_TEST_DSN")
	if err == nil || !strings.Contains(err.Error(), "STRICT_TEST_DSN_FILE") ||
		!strings.Contains(err.Error(), "-allow-env-secrets") {
		t.Fatalf("err = %v, want a refusal naming STRICT_TEST_DSN_FILE and -allow-env-secrets", err)
	}
	t.Setenv("STRICT_TEST_DSN", "")
	p := filepath.Join(t.TempDir(), "dsn")
	if err := os.WriteFile(p, []byte("postgres://u:filepw@db/x\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	t.Setenv("STRICT_TEST_DSN_FILE", p)
	if s, err := ResolveSecret(context.Background(), "env:STRICT_TEST_DSN"); err != nil || s.Value != "postgres://u:filepw@db/x" {
		t.Fatalf("file: %+v, %v", s, err)
	}
}
