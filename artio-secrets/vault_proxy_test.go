package secrets

import (
	"context"
	"net"
	"strings"
	"testing"
)

// The Vault link honours HTTPS_PROXY/NO_PROXY: the read goes through a
// CONNECT tunnel, and TLS inside it is verified against the Vault's own name
// with VAULT_CACERT, never against the proxy. Before, the Vault transport had
// no Proxy at all and always connected directly.
func TestVaultReadGoesThroughTheProxyAndVerifiesTheVault(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv(AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	vault := newRecorder(t, nil)
	ca := caFile(t, vault.Server)
	px := newConnectProxy(t, vault.Listener.Addr().String())
	t.Setenv("HTTPS_PROXY", px.URL())
	_, port, _ := net.SplitHostPort(vault.Listener.Addr().String())
	ref := Ref{Scheme: "vault", Path: "secret/x", Key: "f"}

	// example.com is in httptest's certificate.
	v := &Vault{Address: "https://example.com:" + port, Token: "s.vault-token", CACertFile: ca}
	got, err := v.Resolve(context.Background(), ref)
	if err != nil {
		t.Fatalf("Vault through the proxy: %v", err)
	}
	if got.Value != "leaked" {
		t.Fatalf("read %q", got.Value)
	}
	if tg := px.Targets(); len(tg) != 1 || tg[0] != "example.com:"+port {
		t.Fatalf("proxy tunnels = %v, want one CONNECT to example.com:%s", tg, port)
	}

	// Another name: the proxy tunnels it, the handshake refuses it.
	v = &Vault{Address: "https://wrong.example.net:" + port, Token: "s.vault-token", CACertFile: ca}
	if _, err := v.Resolve(context.Background(), ref); err == nil || !strings.Contains(err.Error(), "certificate") {
		t.Fatalf("a Vault certificate for another name through the proxy: err = %v", err)
	}
	if vault.hits != 1 {
		t.Fatalf("the misnamed attempt reached the Vault (%d hits)", vault.hits)
	}

	// NO_PROXY: never asked (.invalid does not resolve, so the direct
	// attempt fails without leaving the machine).
	t.Setenv("NO_PROXY", ".invalid")
	before := len(px.Targets())
	v = &Vault{Address: "https://vault.invalid:" + port, Token: "s.vault-token", CACertFile: ca}
	_, _ = v.Resolve(context.Background(), ref)
	// Loopback is always direct.
	v = &Vault{Address: vault.URL, Token: "s.vault-token", CACertFile: ca}
	if _, err := v.Resolve(context.Background(), ref); err != nil {
		t.Fatalf("loopback Vault: %v", err)
	}
	if tg := px.Targets(); len(tg) != before {
		t.Fatalf("NO_PROXY or loopback went through the proxy: %v", tg[before:])
	}

	// Malformed: refused, naming the variable, without the password.
	t.Setenv("HTTPS_PROXY", "http://u:s3cret@proxy:notaport")
	v = &Vault{Address: vault.URL, Token: "s.vault-token", CACertFile: ca}
	if _, err := v.Resolve(context.Background(), ref); err == nil ||
		!strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("malformed HTTPS_PROXY: err = %v", err)
	}
}
