package vault_test

import (
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// NewClient refuses VAULT_SKIP_VERIFY=true (and a non-boolean) instead of
// silently verifying anyway, whoever builds the client.
func TestNewClientRefusesVaultSkipVerify(t *testing.T) {
	log, _ := logging.New("ERROR", "test", "")
	for _, tc := range []struct{ val, refused string }{
		{"true", "VAULT_SKIP_VERIFY=true is refused"},
		{"1", "VAULT_SKIP_VERIFY=true is refused"},
		{"yes", "not a boolean"},
		{"false", ""},
		{"", ""},
	} {
		t.Setenv("VAULT_SKIP_VERIFY", tc.val)
		_, err := vault.NewClient(&config.Config{VaultAddr: "https://vault.internal:8200", VaultAuthMethod: config.VaultAuthToken}, log)
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%q refused: %v", tc.val, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%q: err = %v; want %q", tc.val, err, tc.refused)
		}
	}
}

// A Vault answering with a redirect to another https host does not get the
// AppRole secret_id (a 307/308 body) or the token header replayed there.
func TestAVaultRedirectToAnotherHTTPSHostIsRefused(t *testing.T) {
	t.Setenv(vault.AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	var otherHits atomic.Int32
	other := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		otherHits.Add(1)
		_, _ = w.Write([]byte(`{"auth":{"client_token":"t","lease_duration":60}}`))
	}))
	defer other.Close()
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// nosemgrep: go.lang.security.injection.open-redirect.open-redirect -- _test.go only: the target is the test's own second loopback server, to prove a cross-host redirect is refused
		http.Redirect(w, r, other.URL+r.URL.Path, http.StatusPermanentRedirect)
	}))
	defer srv.Close()
	ca := filepath.Join(t.TempDir(), "vault-ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}), 0o600); err != nil {
		t.Fatal(err)
	}
	log, _ := logging.New("ERROR", "test", "")
	c, err := vault.NewClient(&config.Config{
		VaultAddr: srv.URL, VaultCACert: ca, VaultAuthMethod: config.VaultAuthAppRole,
		VaultRoleID: []byte("r"), VaultSecretID: []byte("approle-secret-id"), VaultApproleMount: "approle",
	}, log)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Login(); err == nil || !strings.Contains(err.Error(), "same scheme, host and port") {
		t.Fatalf("login through a cross-host redirect: err = %v", err)
	}
	if n := otherHits.Load(); n != 0 {
		t.Fatalf("the other host was reached %d times", n)
	}
}
