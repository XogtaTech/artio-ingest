package runner

import (
	"os"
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
