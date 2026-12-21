package secrets

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestArtioEndpointsAreHTTPSOrDeclaredLoopback(t *testing.T) {
	for _, tc := range []struct {
		url, allow, refused string // refused: fragment, "" for accepted
	}{
		{"https://vault.internal:8200", "", ""},
		{"https://127.0.0.1:8200", "", ""},
		{"http://vault.internal:8200", "1", "http:// to vault.internal"},
		{"http://10.0.0.5:8200", "1", "http:// to 10.0.0.5"},
		{"http://127.0.0.1:8200", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"http://localhost:8200", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"http://127.0.0.1:8200", "1", ""},
		{"http://127.9.9.9:8200", "true", ""},
		{"http://[::1]:8200", "1", ""},
		{"http://localhost:8200", "1", ""},
		{"http://127.0.0.1.attacker.example:8200", "1", "http:// to 127.0.0.1.attacker.example"},
		{"ftp://vault.internal", "1", `scheme "ftp"`},
		{"vault.internal:8200", "1", ""}, // parsed as scheme "vault.internal"; refused below
		{"", "1", "is not a URL"},
	} {
		t.Setenv(AllowLoopbackHTTPEnv, tc.allow)
		err := CheckArtioEndpoint("VAULT_ADDR", tc.url)
		if tc.url == "vault.internal:8200" {
			if err == nil {
				t.Errorf("%q accepted", tc.url)
			}
			continue
		}
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%q (allow %q) refused: %v", tc.url, tc.allow, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%q (allow %q): err = %v; want %q", tc.url, tc.allow, err, tc.refused)
		}
	}
}

// VAULT_ADDR at a remote http address is refused before a request is made,
// dev flag or not.
func TestVaultAddrOverPlainHTTPIsRefused(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	v := &Vault{Address: "http://vault.internal:8200", Token: "t"}
	_, err := v.Resolve(t.Context(), Ref{Scheme: "vault", Path: "secret/x", Key: "f"})
	if err == nil || !strings.Contains(err.Error(), "https only") {
		t.Fatalf("err = %v", err)
	}
}

// A redirect from https to http is refused, even to loopback with the
// development exception on.
func TestARedirectNeverDowngrades(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	plain := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("{}")) }))
	defer plain.Close()
	tlsSrv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// nosemgrep: go.lang.security.injection.open-redirect.open-redirect -- _test.go only: the redirect target is the test's own loopback server, to prove an https-to-http redirect is refused
		http.Redirect(w, r, plain.URL+r.URL.Path, http.StatusTemporaryRedirect)
	}))
	defer tlsSrv.Close()
	c := tlsSrv.Client()
	c.CheckRedirect = SameOrigin
	_, err := c.Get(tlsSrv.URL + "/v1/secret/data/x")
	if err == nil || !strings.Contains(err.Error(), "refused a redirect from https://") {
		t.Fatalf("err = %v", err)
	}
}
