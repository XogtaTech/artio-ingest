package secrets

import (
	"context"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// recorder is an https server that records what reaches it.
type recorder struct {
	*httptest.Server
	mu      sync.Mutex
	hits    int
	headers []http.Header
	bodies  []string
}

func newRecorder(t *testing.T, h func(w http.ResponseWriter, r *http.Request)) *recorder {
	t.Helper()
	rec := &recorder{}
	rec.Server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		rec.mu.Lock()
		rec.hits++
		rec.headers = append(rec.headers, r.Header.Clone())
		rec.bodies = append(rec.bodies, string(b))
		rec.mu.Unlock()
		if h != nil {
			h(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"data":{"data":{"f":"leaked"},"metadata":{"version":1}}}`))
	}))
	t.Cleanup(rec.Close)
	return rec
}

// caFile writes the httptest certificate (all httptest TLS servers share it)
// as a PEM file for Vault.CACertFile.
func caFile(t *testing.T, srv *httptest.Server) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "ca.pem")
	b := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	if err := os.WriteFile(p, b, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

// An https redirect to another host (or another port) is refused: Go's client
// would replay X-Vault-Token and a 307/308 body to it. Before this rule the
// policy only stopped https-to-http, and the token reached the other host.
func TestAVaultRedirectToAnotherHTTPSHostIsRefusedAndTheTokenStaysHome(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	other := newRecorder(t, nil)
	vault := newRecorder(t, func(w http.ResponseWriter, r *http.Request) {
		// nosemgrep: go.lang.security.injection.open-redirect.open-redirect -- _test.go only: the target is the test's own second loopback server, to prove a cross-host redirect is refused
		http.Redirect(w, r, other.URL+r.URL.Path, http.StatusTemporaryRedirect)
	})
	v := &Vault{Address: vault.URL, Token: "s.vault-token", CACertFile: caFile(t, vault.Server)}
	_, err := v.Resolve(context.Background(), Ref{Scheme: "vault", Path: "secret/x", Key: "f"})
	if err == nil || !strings.Contains(err.Error(), "refused a redirect from https://") || !strings.Contains(err.Error(), "same scheme, host and port") {
		t.Fatalf("err = %v; want the cross-host redirect refused", err)
	}
	if other.hits != 0 {
		t.Fatalf("the other host was reached %d times; headers %v", other.hits, other.headers)
	}
	if got := vault.headers[0].Get("X-Vault-Token"); got != "s.vault-token" {
		t.Fatalf("the vault itself did not get the token: %q", got)
	}
}

// AppRole login carries the secret_id in a POST body; a 307 would replay it.
func TestAVaultLoginRedirectToAnotherHostNeverSendsTheSecretID(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	other := newRecorder(t, nil)
	vault := newRecorder(t, func(w http.ResponseWriter, r *http.Request) {
		// nosemgrep: go.lang.security.injection.open-redirect.open-redirect -- _test.go only: the target is the test's own second loopback server, to prove a cross-host redirect is refused
		http.Redirect(w, r, other.URL+r.URL.Path, http.StatusPermanentRedirect)
	})
	v := &Vault{Address: vault.URL, RoleID: "role", SecretID: "approle-secret-id", CACertFile: caFile(t, vault.Server)}
	if _, err := v.Resolve(context.Background(), Ref{Scheme: "vault", Path: "secret/x", Key: "f"}); err == nil {
		t.Fatal("login through a cross-host redirect succeeded")
	}
	for _, b := range other.bodies {
		if strings.Contains(b, "approle-secret-id") {
			t.Fatal("the secret_id reached the other host")
		}
	}
	if other.hits != 0 {
		t.Fatalf("the other host was reached %d times", other.hits)
	}
}

// A redirect within the same origin is still followed.
func TestASameOriginRedirectIsFollowed(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "")
	t.Setenv("VAULT_SKIP_VERIFY", "")
	var srv *recorder
	srv = newRecorder(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/secret/data/x" {
			http.Redirect(w, r, srv.URL+"/v1/secret/data/y", http.StatusTemporaryRedirect)
			return
		}
		_, _ = w.Write([]byte(`{"data":{"data":{"f":"value"},"metadata":{"version":1}}}`))
	})
	v := &Vault{Address: srv.URL, Token: "t", CACertFile: caFile(t, srv.Server)}
	s, err := v.Resolve(context.Background(), Ref{Scheme: "vault", Path: "secret/x", Key: "f"})
	if err != nil || s.Value != "value" {
		t.Fatalf("same-origin redirect: %+v %v", s, err)
	}
}

func TestSameOriginComparesSchemeHostAndPort(t *testing.T) {
	req := func(raw string) *http.Request {
		u, err := url.Parse(raw)
		if err != nil {
			t.Fatal(err)
		}
		return &http.Request{URL: u}
	}
	from := []*http.Request{req("https://vault.internal:8200/v1/x")}
	for _, tc := range []struct {
		to string
		ok bool
	}{
		{"https://vault.internal:8200/v1/y", true},
		{"https://VAULT.internal:8200/v1/y", true},
		{"https://vault.internal/v1/y", false},        // port 443, not 8200
		{"https://vault.internal:8201/v1/y", false},   // another port
		{"https://attacker.example:8200/v1/y", false}, // another host, https
		{"http://vault.internal:8200/v1/y", false},    // downgrade
	} {
		err := SameOrigin(req(tc.to), from)
		if (err == nil) != tc.ok {
			t.Errorf("%s: err = %v, want followed %v", tc.to, err, tc.ok)
		}
	}
	// The default port is the scheme's.
	if err := SameOrigin(req("https://h:443/b"), []*http.Request{req("https://h/a")}); err != nil {
		t.Errorf("https://h and https://h:443 are one origin: %v", err)
	}
	// Every hop is held to the first request's origin.
	chain := []*http.Request{req("https://h/a"), req("https://h/b")}
	if err := SameOrigin(req("https://other/c"), chain); err == nil {
		t.Error("a later hop to another host was followed")
	}
}

// A Vault built directly (not through VaultFromEnv) still refuses
// VAULT_SKIP_VERIFY=true and remote http.
func TestADirectlyBuiltVaultRefusesSkipVerifyAndRemoteHTTP(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv("VAULT_SKIP_VERIFY", "true")
	v := &Vault{Address: "https://vault.internal:8200", Token: "t"}
	if _, err := v.Resolve(context.Background(), Ref{Scheme: "vault", Path: "secret/x", Key: "f"}); !errors.Is(err, errSkipVerify) {
		t.Fatalf("VAULT_SKIP_VERIFY=true with a direct Vault: err = %v", err)
	}
	t.Setenv("VAULT_SKIP_VERIFY", "maybe")
	if _, err := (&Vault{Address: "https://vault.internal:8200", Token: "t"}).httpClient(); err == nil || !strings.Contains(err.Error(), "not a boolean") {
		t.Fatalf("VAULT_SKIP_VERIFY=maybe: err = %v", err)
	}
	t.Setenv("VAULT_SKIP_VERIFY", "")
	if _, err := (&Vault{Address: "http://vault.internal:8200", Token: "t"}).httpClient(); err == nil || !strings.Contains(err.Error(), "https only") {
		t.Fatalf("http://remote with a direct Vault: err = %v", err)
	}
}

// The AWS and Azure endpoints that carry Artio's credentials follow the same
// rule when set on the struct directly: remote http is refused before any
// credential is used, loopback http only with the development flag.
func TestCloudSecretStoreEndpointsAreHTTPS(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	a := &AWS{Region: "eu-west-1", Endpoint: "http://secretsmanager.internal", AccessKeyID: "AKID", SecretAccessKey: "s"}
	if _, err := a.Resolve(context.Background(), Ref{Scheme: "awssm", Path: "x"}); err == nil || !strings.Contains(err.Error(), "AWS_ENDPOINT_URL_SECRETS_MANAGER is http://") {
		t.Fatalf("aws http://remote: err = %v", err)
	}
	for _, z := range []*Azure{
		{TenantID: "t", ClientID: "c", ClientSecret: "s", VaultEndpoint: "http://kv.internal"},
		{TenantID: "t", ClientID: "c", ClientSecret: "s", AuthorityHost: "http://login.internal"},
	} {
		if _, err := z.Resolve(context.Background(), Ref{Scheme: "azkv", Path: "kv/name", Raw: "azkv:kv/name"}); err == nil || !strings.Contains(err.Error(), "https only") {
			t.Fatalf("azure %+v: err = %v", z, err)
		}
	}
	t.Setenv(AllowLoopbackHTTPEnv, "")
	a = &AWS{Region: "eu-west-1", Endpoint: "http://127.0.0.1:4566", AccessKeyID: "AKID", SecretAccessKey: "s"}
	if _, err := a.Resolve(context.Background(), Ref{Scheme: "awssm", Path: "x"}); err == nil || !strings.Contains(err.Error(), AllowLoopbackHTTPEnv+"=1") {
		t.Fatalf("aws loopback http without the flag: err = %v", err)
	}
}

// The AWS and Azure clients carry signed headers, X-IDENTITY-HEADER and a
// token request's body (the client secret): their redirect policy is the
// same-origin one.
func TestCloudSecretStoreClientsFollowRedirectsOnlyWithinOneOrigin(t *testing.T) {
	u1, _ := url.Parse("https://secretsmanager.eu-west-1.amazonaws.com/")
	u2, _ := url.Parse("https://attacker.example/")
	via := []*http.Request{{URL: u1}}
	for name, c := range map[string]*http.Client{
		"aws":   (&AWS{}).httpClient(),
		"azure": (&Azure{}).httpClient(),
	} {
		if c.CheckRedirect == nil {
			t.Fatalf("%s: no redirect policy (Go's default follows to any host)", name)
		}
		if err := c.CheckRedirect(&http.Request{URL: u2}, via); err == nil {
			t.Errorf("%s: a redirect to another https host is followed", name)
		}
		if err := c.CheckRedirect(&http.Request{URL: u1}, via); err != nil {
			t.Errorf("%s: a same-origin redirect is refused: %v", name, err)
		}
	}
}
