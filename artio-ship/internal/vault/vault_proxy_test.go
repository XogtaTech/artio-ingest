package vault

import (
	"encoding/pem"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
)

// The Vault link honours HTTPS_PROXY/NO_PROXY: the AppRole login goes
// through a CONNECT tunnel, and TLS inside it is verified against the
// Vault's own name with -vault-cacert, never against the proxy. Before, the
// transport had no Proxy and always connected directly.
func TestVaultLoginGoesThroughTheProxyAndVerifiesTheVault(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv(AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	var hits atomic.Int32
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"auth":{"client_token":"s.test","lease_duration":3600}}`))
	}))
	t.Cleanup(srv.Close)
	ca := filepath.Join(t.TempDir(), "vault-ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw}), 0o600); err != nil {
		t.Fatal(err)
	}
	px := newConnectProxy(t, srv.Listener.Addr().String())
	t.Setenv("HTTPS_PROXY", px.URL())
	_, port, _ := net.SplitHostPort(srv.Listener.Addr().String())
	login := func(addr string) error {
		cfg := &config.Config{
			VaultAddr: addr, VaultCACert: ca, VaultAuthMethod: config.VaultAuthAppRole,
			VaultRoleID: []byte("r"), VaultSecretID: []byte("s"), VaultApproleMount: "approle",
		}
		log, _ := logging.New("ERROR", "test", "")
		c, err := NewClient(cfg, log)
		if err != nil {
			return err
		}
		return c.Login()
	}

	// example.com is in httptest's certificate.
	if err := login("https://example.com:" + port); err != nil {
		t.Fatalf("Vault through the proxy: %v", err)
	}
	if tg := px.Targets(); len(tg) != 1 || tg[0] != "example.com:"+port {
		t.Fatalf("proxy tunnels = %v, want one CONNECT to example.com:%s", tg, port)
	}
	if err := login("https://wrong.example.net:" + port); err == nil || !strings.Contains(err.Error(), "certificate") {
		t.Fatalf("a Vault certificate for another name through the proxy: err = %v", err)
	}
	if hits.Load() != 1 {
		t.Fatalf("the misnamed attempt reached the Vault (%d hits)", hits.Load())
	}

	t.Setenv("NO_PROXY", ".invalid")
	before := len(px.Targets())
	_ = login("https://vault.invalid:" + port)
	if err := login(srv.URL); err != nil {
		t.Fatalf("loopback Vault: %v", err)
	}
	if tg := px.Targets(); len(tg) != before {
		t.Fatalf("NO_PROXY or loopback went through the proxy: %v", tg[before:])
	}

	t.Setenv("HTTPS_PROXY", "http://u:s3cret@proxy:notaport")
	if err := login(srv.URL); err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("malformed HTTPS_PROXY: err = %v", err)
	}
}
