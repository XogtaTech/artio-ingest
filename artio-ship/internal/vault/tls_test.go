package vault_test

import (
	"encoding/pem"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// The Vault's certificate chain and name are always verified. httptest's
// certificate is for 127.0.0.1, ::1 and example.com, signed by itself.
func TestVaultTLSIsVerified(t *testing.T) {
	srv := httptest.NewTLSServer((&mockVault{}).handler())
	defer srv.Close()
	ca := filepath.Join(t.TempDir(), "vault-ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}), 0o600); err != nil {
		t.Fatal(err)
	}
	login := func(addr, caFile string) error {
		cfg := &config.Config{
			VaultAddr: addr, VaultCACert: caFile, VaultAuthMethod: config.VaultAuthAppRole,
			VaultRoleID: []byte("r"), VaultSecretID: []byte("s"), VaultApproleMount: "approle",
		}
		log, _ := logging.New("ERROR", "test", "")
		c, err := vault.NewClient(cfg, log)
		if err != nil {
			return err
		}
		return c.Login()
	}

	if err := login(srv.URL, ca); err != nil {
		t.Fatalf("with the Vault's CA: %v", err)
	}
	if err := login(srv.URL, ""); err == nil || !strings.Contains(err.Error(), "certificate") {
		t.Fatalf("a Vault whose CA is not trusted was accepted: %v", err)
	}
	// Same server and a trusted chain, reached at a name its certificate
	// does not carry.
	other := strings.Replace(srv.URL, "127.0.0.1", "localhost", 1)
	if err := login(other, ca); err == nil || !strings.Contains(err.Error(), "localhost") {
		t.Fatalf("a Vault reached at a name its certificate does not carry was accepted: %v", err)
	}
	bad := filepath.Join(t.TempDir(), "empty.pem")
	_ = os.WriteFile(bad, []byte("not a certificate"), 0o600)
	if err := login(srv.URL, bad); err == nil {
		t.Fatal("a CA file with no certificate was accepted")
	}
}
