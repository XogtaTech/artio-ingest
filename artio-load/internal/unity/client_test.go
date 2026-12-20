package unity

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

// A real Databricks workspace is not reachable from a test, so what is
// exercised here is everything up to the wire: request shape, path
// construction, escaping, auth, and how failures are reported. Those are the
// parts that fail silently or fail confusingly.

func testClient(t *testing.T, handler http.HandlerFunc) (*Client, func()) {
	t.Helper()
	server := httptest.NewServer(handler)
	c := NewClient(Config{Host: server.URL, Token: "tok"})
	// The constructor pins TLS for real hosts; the test server is plain http.
	c.http = server.Client()
	return c, server.Close
}

func TestSetTagPostsTheBareAssignment(t *testing.T) {
	// The API takes the EntityTagAssignment object directly, not wrapped in an
	// envelope — an easy thing to get wrong and a 400 that says little.
	var gotPath, gotAuth string
	var body assignment
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		gotPath, gotAuth = r.URL.Path, r.Header.Get("Authorization")
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.customers.card_number", ClassKey, "pci")
	if err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if gotPath != tagsPath {
		t.Errorf("path = %q, want %q", gotPath, tagsPath)
	}
	if gotAuth != "Bearer tok" {
		t.Errorf("auth = %q", gotAuth)
	}
	if body.EntityType != "columns" {
		t.Errorf("entity_type = %q, want columns", body.EntityType)
	}
	if body.EntityName != "main.raw.customers.card_number" {
		t.Errorf("entity_name = %q", body.EntityName)
	}
	if body.TagKey != ClassKey || body.TagValue != "pci" {
		t.Errorf("tag = %q/%q", body.TagKey, body.TagValue)
	}
}

func TestAnExistingTagIsUpdatedNotFailed(t *testing.T) {
	// Create and update are separate operations, so re-publishing an unchanged
	// classification would otherwise fail on every column that already has a
	// tag — which is every column, every run after the first.
	var methods []string
	var patchQuery string
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		methods = append(methods, r.Method)
		if r.Method == http.MethodPost {
			w.WriteHeader(http.StatusConflict)
			_, _ = w.Write([]byte(`{"error_code":"ALREADY_EXISTS","message":"tag exists"}`))
			return
		}
		patchQuery = r.URL.RawQuery
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pii"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if len(methods) != 2 || methods[0] != http.MethodPost || methods[1] != http.MethodPatch {
		t.Fatalf("methods = %v, want POST then PATCH", methods)
	}
	if !strings.Contains(patchQuery, "update_mask=") {
		t.Errorf("PATCH is missing update_mask: %q", patchQuery)
	}
}

func TestTagKeyIsEscapedInThePath(t *testing.T) {
	// Governed tag keys are hierarchical and may contain a slash. Unescaped it
	// routes to no endpoint and 404s — a failure that looks like the API is
	// missing rather than like a client bug.
	var gotPath string
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.EscapedPath()
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	if err := c.DeleteTag(context.Background(), "main.raw.t.c", "Field/Shared Services"); err != nil {
		t.Fatalf("DeleteTag: %v", err)
	}
	if strings.Contains(gotPath, "Field/Shared") {
		t.Fatalf("tag key was not escaped: %s", gotPath)
	}
	if !strings.Contains(gotPath, url.PathEscape("Field/Shared Services")) {
		t.Fatalf("escaped key missing from path: %s", gotPath)
	}
}

func TestDeletingAMissingTagIsSuccess(t *testing.T) {
	// The desired state is "this tag is not here". Failing because it was
	// already absent would make every run after a declassification error.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
		_, _ = w.Write([]byte(`{"error_code":"NOT_FOUND","message":"no such tag"}`))
	})
	defer done()

	if err := c.DeleteTag(context.Background(), "main.raw.t.c", ClassKey); err != nil {
		t.Fatalf("a missing tag was reported as a failure: %v", err)
	}
}

func TestPermissionErrorCarriesTheReason(t *testing.T) {
	// The message people will actually see: APPLY TAG is a distinct privilege
	// and its absence is the most likely first failure.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error_code":"PERMISSION_DENIED","message":"requires APPLY TAG"}`))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
	if err == nil {
		t.Fatal("a 403 was treated as success")
	}
	if !strings.Contains(err.Error(), "PERMISSION_DENIED") || !strings.Contains(err.Error(), "APPLY TAG") {
		t.Fatalf("error loses the reason: %v", err)
	}
}

func TestTokenIsNeverInAnError(t *testing.T) {
	// Errors from here reach logs and run manifests.
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte("boom"))
	})
	defer done()

	err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
	if err == nil {
		t.Fatal("expected an error")
	}
	if strings.Contains(err.Error(), "tok") {
		t.Fatalf("the token leaked into an error: %v", err)
	}
}

func TestSetColumnTagsCoversEveryKeyAndClearsDeclassified(t *testing.T) {
	var sets, deletes int
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodPost:
			sets++
		case http.MethodDelete:
			deletes++
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	})
	defer done()

	n, err := c.SetColumnTags(context.Background(), "main.raw.customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token", Contract: "c"}},
		[]string{"last_name"})
	if err != nil {
		t.Fatalf("SetColumnTags: %v", err)
	}
	if n != 1 {
		t.Errorf("tagged %d columns, want 1", n)
	}
	if sets != len(TagKeys()) {
		t.Errorf("set %d tags, want %d", sets, len(TagKeys()))
	}
	if deletes != len(TagKeys()) {
		t.Errorf("cleared %d tags, want %d", deletes, len(TagKeys()))
	}
}

func TestTaggingStopsAtTheFirstFailure(t *testing.T) {
	// Continuing past an auth or privilege failure just produces the same
	// error N more times and buries the first one, which is the one that says
	// what to fix.
	var calls int
	c, done := testClient(t, func(w http.ResponseWriter, r *http.Request) {
		calls++
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"error_code":"PERMISSION_DENIED","message":"no"}`))
	})
	defer done()

	_, err := c.SetColumnTags(context.Background(), "main.raw.t", []Column{
		{Name: "a", Class: "pii", Mode: "fpe"},
		{Name: "b", Class: "pii", Mode: "fpe"},
	}, nil)
	if err == nil {
		t.Fatal("expected a failure")
	}
	if calls != 1 {
		t.Fatalf("made %d calls after a permission failure, want 1", calls)
	}
}

func TestConfigFromEnvAbsentIsNotAnError(t *testing.T) {
	t.Setenv("ARTIO_UNITY_HOST", "")
	t.Setenv("ARTIO_UNITY_TOKEN", "")
	_, configured, err := ConfigFromEnv()
	if err != nil || configured {
		t.Fatalf("absent config: configured=%v err=%v", configured, err)
	}
}

func TestPartialConfigIsAnError(t *testing.T) {
	// Always a mistake: somebody meant to turn this on.
	t.Setenv("ARTIO_UNITY_HOST", "https://w.cloud.databricks.com")
	t.Setenv("ARTIO_UNITY_TOKEN", "")
	_, _, err := ConfigFromEnv()
	if err == nil {
		t.Fatal("partial configuration was accepted")
	}
	if !strings.Contains(err.Error(), "ARTIO_UNITY_TOKEN") {
		t.Fatalf("error does not name what is missing: %v", err)
	}
}

func TestPlaintextHostIsRefused(t *testing.T) {
	t.Setenv("ARTIO_UNITY_HOST", "http://w.cloud.databricks.com")
	t.Setenv("ARTIO_UNITY_TOKEN", "tok")
	if _, _, err := ConfigFromEnv(); err == nil {
		t.Fatal("a plaintext host was accepted")
	}
}

func TestHostWithApiSuffixIsRefused(t *testing.T) {
	// The docs are explicit that the configured host excludes /api, and the
	// resulting 404 would otherwise look like the endpoint does not exist.
	t.Setenv("ARTIO_UNITY_HOST", "https://w.cloud.databricks.com/api")
	t.Setenv("ARTIO_UNITY_TOKEN", "tok")
	if _, _, err := ConfigFromEnv(); err == nil {
		t.Fatal("a host with an /api suffix was accepted")
	}
}

// ── OAuth client credentials ──────────────────────────────────────────
//
// A workspace that has retired personal access tokens issues a service
// principal instead, and the grant is the only way in. What is exercised here
// is the same slice as above — everything up to the wire — plus the two things
// that are silent when wrong: that the secret stays in the body, and that a
// token is reused rather than minted per request.

// oauthServer answers the token endpoint and the tag API from one handler, so
// a test sees the whole exchange in order.
type oauthServer struct {
	mints    int
	tags     int
	form     url.Values
	tokenURL string
	auth     []string

	// expires is what the token endpoint claims, and issued is the token it
	// hands out (suffixed with the mint count, so reuse is visible).
	expires int
}

func (s *oauthServer) handler(t *testing.T) http.HandlerFunc {
	t.Helper()
	return func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == tokenPath {
			s.mints++
			s.tokenURL = r.URL.String()
			if err := r.ParseForm(); err != nil {
				t.Errorf("token request body is not a form: %v", err)
			}
			s.form = r.PostForm
			expires := s.expires
			if expires == 0 {
				expires = 3600
			}
			w.Header().Set("Content-Type", "application/json")
			// nosemgrep: go.lang.security.audit.xss.no-fprintf-to-responsewriter.no-fprintf-to-responsewriter -- test-only: fake OAuth server in client_test.go; the body is a fixed JSON literal filled with two integers (mints, expires), no request data
			fmt.Fprintf(w, `{"access_token":"minted-%d","token_type":"Bearer","expires_in":%d}`,
				s.mints, expires)
			return
		}
		s.tags++
		s.auth = append(s.auth, r.Header.Get("Authorization"))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{}`))
	}
}

func oauthClient(t *testing.T, s *oauthServer) (*Client, func()) {
	t.Helper()
	server := httptest.NewServer(s.handler(t))
	c := NewClient(Config{
		Host:         server.URL,
		ClientID:     "sp-1234",
		ClientSecret: "very-secret",
	})
	c.http = server.Client()
	return c, server.Close
}

func TestClientCredentialsMintABearer(t *testing.T) {
	s := &oauthServer{}
	c, done := oauthClient(t, s)
	defer done()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if s.mints != 1 {
		t.Fatalf("minted %d tokens for one call, want 1", s.mints)
	}
	if got := s.form.Get("grant_type"); got != "client_credentials" {
		t.Errorf("grant_type = %q", got)
	}
	if got := s.form.Get("scope"); got != tokenScope {
		t.Errorf("scope = %q, want %q", got, tokenScope)
	}
	if got := s.form.Get("client_id"); got != "sp-1234" {
		t.Errorf("client_id = %q", got)
	}
	if got := s.form.Get("client_secret"); got != "very-secret" {
		t.Errorf("client_secret did not travel in the body: %q", got)
	}
	if len(s.auth) != 1 || s.auth[0] != "Bearer minted-1" {
		t.Fatalf("the API call did not present the minted token: %v", s.auth)
	}
}

func TestTheClientSecretStaysOutOfTheURL(t *testing.T) {
	// A query string is recorded by every proxy and access log on the path,
	// which is the difference between a secret and a published one.
	s := &oauthServer{}
	c, done := oauthClient(t, s)
	defer done()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if strings.Contains(s.tokenURL, "very-secret") || strings.Contains(s.tokenURL, "sp-1234") {
		t.Fatalf("the credentials reached the URL: %s", s.tokenURL)
	}
	if s.tokenURL != tokenPath {
		t.Errorf("token URL = %q, want %q", s.tokenURL, tokenPath)
	}
}

func TestAMintedTokenIsReusedAcrossCalls(t *testing.T) {
	// A classification publish is three tags per column. Minting per request
	// would multiply every publish by two round trips and hit the token
	// endpoint's rate limit long before the API's.
	s := &oauthServer{}
	c, done := oauthClient(t, s)
	defer done()

	n, err := c.SetColumnTags(context.Background(), "main.raw.customers",
		[]Column{
			{Name: "card_number", Class: "pci", Mode: "vault-token", Contract: "c"},
			{Name: "last_name", Class: "pii", Mode: "fpe", Contract: "c"},
		}, nil)
	if err != nil {
		t.Fatalf("SetColumnTags: %v", err)
	}
	if n != 2 {
		t.Fatalf("tagged %d columns", n)
	}
	if s.mints != 1 {
		t.Fatalf("minted %d tokens for %d API calls, want 1", s.mints, s.tags)
	}
}

func TestTheTokenIsRenewedBeforeItExpires(t *testing.T) {
	// A token that expires between the check and the request arrives as a
	// 401, and the run would report a permission problem it does not have.
	s := &oauthServer{expires: 3600}
	c, done := oauthClient(t, s)
	defer done()

	now := time.Now()
	c.now = func() time.Time { return now }

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("first SetTag: %v", err)
	}
	// Still inside the cached window, a minute and a half from expiry.
	now = now.Add(3600*time.Second - 90*time.Second)
	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("second SetTag: %v", err)
	}
	if s.mints != 1 {
		t.Fatalf("minted %d tokens while the first was still good", s.mints)
	}
	// Inside the last minute: renewed rather than used until it fails.
	now = now.Add(45 * time.Second)
	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("third SetTag: %v", err)
	}
	if s.mints != 2 {
		t.Fatalf("minted %d tokens, want a second inside the refresh margin", s.mints)
	}
	if last := s.auth[len(s.auth)-1]; last != "Bearer minted-2" {
		t.Fatalf("the renewed token was not used: %q", last)
	}
}

func TestAStaticTokenMintsNothing(t *testing.T) {
	// The path every existing deployment is on.
	s := &oauthServer{}
	server := httptest.NewServer(s.handler(t))
	defer server.Close()
	c := NewClient(Config{Host: server.URL, Token: "pat"})
	c.http = server.Client()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if s.mints != 0 {
		t.Fatalf("a static token still went to the token endpoint %d time(s)", s.mints)
	}
	if len(s.auth) != 1 || s.auth[0] != "Bearer pat" {
		t.Fatalf("the static token was not presented: %v", s.auth)
	}
}

func TestAStaticTokenWinsOverClientCredentials(t *testing.T) {
	// Both configured is ambiguous, and the ambiguity is resolved the safe
	// way: the identity a running pipeline already acts as does not change
	// because somebody added credentials for a future migration.
	s := &oauthServer{}
	server := httptest.NewServer(s.handler(t))
	defer server.Close()
	c := NewClient(Config{
		Host: server.URL, Token: "pat", ClientID: "sp", ClientSecret: "shh",
	})
	c.http = server.Client()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatalf("SetTag: %v", err)
	}
	if s.mints != 0 || s.auth[0] != "Bearer pat" {
		t.Fatalf("mints=%d auth=%v", s.mints, s.auth)
	}
}

func TestTheClientSecretIsNeverInAnError(t *testing.T) {
	// A refused grant is the most likely first failure of this path, and its
	// error goes to logs and run manifests.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"invalid_client","error_description":"secret expired"}`))
	}))
	defer server.Close()
	c := NewClient(Config{Host: server.URL, ClientID: "sp-1234", ClientSecret: "very-secret"})
	c.http = server.Client()

	err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
	if err == nil {
		t.Fatal("a refused grant was treated as success")
	}
	if strings.Contains(err.Error(), "very-secret") {
		t.Fatalf("the client secret leaked into an error: %v", err)
	}
	if !strings.Contains(err.Error(), "invalid_client") {
		t.Fatalf("error loses the reason: %v", err)
	}
}

func TestATokenResponseWithoutATokenIsAnError(t *testing.T) {
	// Some gateways answer 200 with an error body. Presenting an empty bearer
	// would blame the tag API for a 401 the grant caused.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"error":"unauthorized_client","error_description":"no"}`))
	}))
	defer server.Close()
	c := NewClient(Config{Host: server.URL, ClientID: "sp", ClientSecret: "shh"})
	c.http = server.Client()

	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err == nil {
		t.Fatal("an empty access_token was accepted")
	}
}

func TestClientCredentialsAreReadFromTheEnvironment(t *testing.T) {
	t.Setenv("ARTIO_UNITY_HOST", "https://w.cloud.databricks.com")
	t.Setenv("ARTIO_UNITY_TOKEN", "")
	t.Setenv("ARTIO_UNITY_CLIENT_ID", "sp-1234")
	t.Setenv("ARTIO_UNITY_CLIENT_SECRET", "very-secret")

	cfg, configured, err := ConfigFromEnv()
	if err != nil || !configured {
		t.Fatalf("client credentials rejected: configured=%v err=%v", configured, err)
	}
	if cfg.ClientID != "sp-1234" || cfg.ClientSecret != "very-secret" {
		t.Fatalf("credentials not read: %+v", cfg.ClientID)
	}
	if !cfg.oauth() {
		t.Fatal("a client-credentials config does not mint its own token")
	}
}

func TestHalfConfiguredClientCredentialsAreRefused(t *testing.T) {
	// Same rule as the static token: partial configuration is always somebody
	// meaning to turn this on.
	for _, tc := range []struct{ id, secret, want string }{
		{"sp-1234", "", "ARTIO_UNITY_CLIENT_SECRET"},
		{"", "very-secret", "ARTIO_UNITY_CLIENT_ID"},
	} {
		t.Setenv("ARTIO_UNITY_HOST", "https://w.cloud.databricks.com")
		t.Setenv("ARTIO_UNITY_TOKEN", "")
		t.Setenv("ARTIO_UNITY_CLIENT_ID", tc.id)
		t.Setenv("ARTIO_UNITY_CLIENT_SECRET", tc.secret)
		_, _, err := ConfigFromEnv()
		if err == nil {
			t.Fatalf("id=%q secret=%q was accepted", tc.id, tc.secret)
		}
		if !strings.Contains(err.Error(), tc.want) {
			t.Errorf("error does not name what is missing (%s): %v", tc.want, err)
		}
	}
}

func TestOnlyClientCredentialsWithNoHostIsStillPartial(t *testing.T) {
	t.Setenv("ARTIO_UNITY_HOST", "")
	t.Setenv("ARTIO_UNITY_TOKEN", "")
	t.Setenv("ARTIO_UNITY_CLIENT_ID", "sp")
	t.Setenv("ARTIO_UNITY_CLIENT_SECRET", "shh")
	_, configured, err := ConfigFromEnv()
	if err == nil {
		t.Fatal("credentials with nowhere to send them were accepted")
	}
	if configured {
		t.Fatal("a partial configuration reported itself configured")
	}
	if !strings.Contains(err.Error(), "ARTIO_UNITY_HOST") {
		t.Errorf("error does not name the missing host: %v", err)
	}
}
