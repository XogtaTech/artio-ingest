package secrets

import (
	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"

	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestParseAcceptsEverySchemeAndRejectsTheRest(t *testing.T) {
	for _, tc := range []struct {
		raw          string
		scheme, path string
		key          string
		ok           bool
	}{
		{"env:PATIENT_DSN", "env", "PATIENT_DSN", "", true},
		{"file:/run/secrets/dsn", "file", "/run/secrets/dsn", "", true},
		{"vault:secret/data/claims/db#dsn", "vault", "secret/data/claims/db", "dsn", true},
		{"awssm:prod/claims/db#dsn", "awssm", "prod/claims/db", "dsn", true},
		{"awssm:arn:aws:secretsmanager:eu-west-1:123:secret:x-AbCdEf", "awssm", "arn:aws:secretsmanager:eu-west-1:123:secret:x-AbCdEf", "", true},
		{"azkv:claims-kv/claims-db-dsn", "azkv", "claims-kv/claims-db-dsn", "", true},
		{"postgres://user:pw@host/db", "", "", "", false},
		{"env:", "", "", "", false},
		{"s3:bucket/key", "", "", "", false},
		{"", "", "", "", false},
	} {
		r, err := Parse(tc.raw)
		if (err == nil) != tc.ok {
			t.Errorf("%q: err=%v, want ok=%v", tc.raw, err, tc.ok)
			continue
		}
		if tc.ok && (r.Scheme != tc.scheme || r.Path != tc.path || r.Key != tc.key) {
			t.Errorf("%q parsed to %+v", tc.raw, r)
		}
		if IsRef(tc.raw) != tc.ok {
			t.Errorf("IsRef(%q) = %v", tc.raw, !tc.ok)
		}
	}
}

func TestEnvAndFileCarryAPreviousValueForRotation(t *testing.T) {
	t.Setenv("ARTIO_ALLOW_ENV_SECRETS", "1")
	t.Setenv("DSN", "pw2")
	t.Setenv("DSN_PREVIOUS", "pw1")
	r := New(nil)
	s, err := r.Resolve(context.Background(), "env:DSN")
	if err != nil || s.Value != "pw2" || s.Previous != "pw1" {
		t.Fatalf("%+v %v", s, err)
	}
	if _, err := r.Resolve(context.Background(), "env:UNSET_FOR_TEST"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("unset var: %v", err)
	}
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "dsn"), []byte("  file-pw2\n"), 0o600)
	os.WriteFile(filepath.Join(dir, "dsn.previous"), []byte("file-pw1\n"), 0o600)
	s, err = r.Resolve(context.Background(), "file:"+filepath.Join(dir, "dsn"))
	if err != nil || s.Value != "file-pw2" || s.Previous != "file-pw1" {
		t.Fatalf("%+v %v", s, err)
	}
	if _, err := r.Resolve(context.Background(), "file:"+filepath.Join(dir, "missing")); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing file: %v", err)
	}
}

func TestUnconfiguredBackendSaysWhatIsMissing(t *testing.T) {
	_, err := New(nil).Resolve(context.Background(), "vault:secret/data/x#y")
	if !errors.Is(err, ErrNotConfigured) || !strings.Contains(err.Error(), "vault") {
		t.Fatalf("%v", err)
	}
}

// A backend that counts reads and can be rotated between them.
type fakeBackend struct {
	mu      sync.Mutex
	reads   int
	current string
	prev    string
}

func (f *fakeBackend) Resolve(context.Context, Ref) (Secret, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.reads++
	return Secret{Value: f.current, Previous: f.prev, Version: f.current}, nil
}

func TestResolveCachesUntilTTLAndRefreshBypassesIt(t *testing.T) {
	fb := &fakeBackend{current: "v1"}
	r := New(map[string]Backend{"vault": fb})
	r.TTL = 50 * time.Millisecond
	for i := 0; i < 3; i++ {
		if s, _ := r.Resolve(context.Background(), "vault:a/b"); s.Value != "v1" {
			t.Fatal(s)
		}
	}
	if fb.reads != 1 {
		t.Fatalf("backend read %d times inside the TTL", fb.reads)
	}
	fb.current = "v2"
	if s, _ := r.Refresh(context.Background(), "vault:a/b"); s.Value != "v2" || fb.reads != 2 {
		t.Fatalf("refresh: %+v reads=%d", s, fb.reads)
	}
	time.Sleep(60 * time.Millisecond)
	fb.current = "v3"
	if s, _ := r.Resolve(context.Background(), "vault:a/b"); s.Value != "v3" {
		t.Fatalf("after TTL: %+v", s)
	}
}

func TestUseTriesCurrentThenPreviousThenAFreshRead(t *testing.T) {
	fb := &fakeBackend{current: "new", prev: "old"}
	r := New(map[string]Backend{"vault": fb})

	// The database has not learned the new password yet: the old one works.
	var tried []string
	err := r.Use(context.Background(), "vault:a/b", func(v string) error {
		tried = append(tried, v)
		if v == "old" {
			return nil
		}
		return ErrRejected
	})
	if err != nil || strings.Join(tried, ",") != "new,old" {
		t.Fatalf("err=%v tried=%v", err, tried)
	}

	// The cache is stale: both cached values are refused, a fresh read
	// brings the value that works.
	fb.current, fb.prev = "newer", "new"
	tried = nil
	err = r.Use(context.Background(), "vault:a/b", func(v string) error {
		tried = append(tried, v)
		if v == "newer" {
			return nil
		}
		return ErrRejected
	})
	if err != nil || strings.Join(tried, ",") != "new,old,newer" {
		t.Fatalf("err=%v tried=%v", err, tried)
	}

	// A failure that is not a rejection is not retried with older secrets.
	tried = nil
	boom := errors.New("connection refused")
	err = r.Use(context.Background(), "vault:a/b", func(v string) error {
		tried = append(tried, v)
		return boom
	})
	if !errors.Is(err, boom) || len(tried) != 1 {
		t.Fatalf("err=%v tried=%v", err, tried)
	}

	// Everything refused: the rejection comes back, after one fresh read.
	before := fb.reads
	err = r.Use(context.Background(), "vault:a/b", func(string) error { return ErrRejected })
	if !errors.Is(err, ErrRejected) || fb.reads != before+1 {
		t.Fatalf("err=%v reads=%d", err, fb.reads-before)
	}
}

// ---------------------------------------------------------------- Vault --

// kvServer is enough of Vault for KV v2 reads with versions and AppRole.
func kvServer(t *testing.T, versions map[int]map[string]any, destroyed map[int]bool) (*httptest.Server, *[]string) {
	t.Helper()
	// A test Vault on this host's loopback, over plain http: the development
	// exception, which has to be asked for (endpoint_test.go).
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	var seen []string
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Method+" "+r.URL.RequestURI()+" token="+r.Header.Get("X-Vault-Token"))
		mu.Unlock()
		switch {
		case r.Method == "POST" && r.URL.Path == "/v1/auth/approle/login":
			var body map[string]string
			json.NewDecoder(r.Body).Decode(&body)
			if body["role_id"] != "rid" || body["secret_id"] != "sid" {
				http.Error(w, `{"errors":["invalid role or secret ID"]}`, 400)
				return
			}
			json.NewEncoder(w).Encode(map[string]any{"auth": map[string]any{"client_token": "tok-1", "lease_duration": 3600}})
		case r.Method == "GET" && r.URL.Path == "/v1/secret/data/claims/db":
			if r.Header.Get("X-Vault-Token") != "tok-1" {
				http.Error(w, `{"errors":["permission denied"]}`, 403)
				return
			}
			cur := 0
			for v := range versions {
				if v > cur {
					cur = v
				}
			}
			want := cur
			if q := r.URL.Query().Get("version"); q != "" {
				want = atoi(q)
			}
			data, ok := versions[want]
			if !ok {
				http.Error(w, `{"errors":[]}`, 404)
				return
			}
			meta := map[string]any{"version": want, "destroyed": destroyed[want], "deletion_time": ""}
			if destroyed[want] {
				data = nil
			}
			json.NewEncoder(w).Encode(map[string]any{"data": map[string]any{"data": data, "metadata": meta}})
		default:
			http.Error(w, `{"errors":[]}`, 404)
		}
	}))
	t.Cleanup(srv.Close)
	return srv, &seen
}

func atoi(s string) int {
	n := 0
	for _, c := range s {
		n = n*10 + int(c-'0')
	}
	return n
}

func TestVaultReadsCurrentAndPreviousVersionsWithAppRole(t *testing.T) {
	srv, seen := kvServer(t, map[int]map[string]any{
		1: {"dsn": "postgres://u:pw1@db/claims", "host": "db"},
		2: {"dsn": "postgres://u:pw2@db/claims", "host": "db"},
	}, nil)
	v := &Vault{Address: srv.URL, RoleID: "rid", SecretID: "sid"}
	r := New(map[string]Backend{"vault": v})

	s, err := r.Resolve(context.Background(), "vault:secret/data/claims/db#dsn")
	if err != nil {
		t.Fatal(err)
	}
	if s.Value != "postgres://u:pw2@db/claims" || s.Version != "2" || s.Previous != "postgres://u:pw1@db/claims" || s.PreviousVersion != "1" {
		t.Fatalf("%+v", s)
	}
	// The short form completes to the data path, and the login is reused.
	if _, err := r.Refresh(context.Background(), "vault:secret/claims/db#dsn"); err != nil {
		t.Fatal(err)
	}
	logins := 0
	for _, l := range *seen {
		if strings.Contains(l, "approle/login") {
			logins++
		}
	}
	if logins != 1 {
		t.Fatalf("logged in %d times: %v", logins, *seen)
	}
	// A structured secret with no key and several fields is refused with
	// the field names, so the fix is obvious.
	_, err = r.Resolve(context.Background(), "vault:secret/data/claims/db")
	if err == nil || !strings.Contains(err.Error(), "#key") || !strings.Contains(err.Error(), "dsn") {
		t.Fatalf("no-key error: %v", err)
	}
	if _, err := r.Resolve(context.Background(), "vault:secret/data/claims/db#nope"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing key: %v", err)
	}
}

func TestVaultSkipsADestroyedPreviousVersion(t *testing.T) {
	srv, _ := kvServer(t, map[int]map[string]any{
		1: {"value": "pw1"},
		2: {"value": "pw2"},
	}, map[int]bool{1: true})
	r := New(map[string]Backend{"vault": &Vault{Address: srv.URL, Token: "tok-1"}})
	s, err := r.Resolve(context.Background(), "vault:secret/data/claims/db")
	if err != nil || s.Value != "pw2" || s.Previous != "" {
		t.Fatalf("%+v %v", s, err)
	}
}

func TestVaultRefusesToStartWithoutCredentials(t *testing.T) {
	srv, _ := kvServer(t, nil, nil)
	_, err := New(map[string]Backend{"vault": &Vault{Address: srv.URL}}).Resolve(context.Background(), "vault:secret/data/x")
	if err == nil || !strings.Contains(err.Error(), "VAULT_TOKEN") {
		t.Fatalf("%v", err)
	}
}

// ------------------------------------------------------------------ AWS --

// The worked example from the SigV4 documentation, so the signer is checked
// against AWS's own arithmetic rather than against itself.
func TestSigV4MatchesTheDocumentedExample(t *testing.T) {
	req, _ := http.NewRequest(http.MethodGet, "https://iam.amazonaws.com/?Action=ListUsers&Version=2010-05-08", nil)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded; charset=utf-8")
	now := time.Date(2015, 8, 30, 12, 36, 0, 0, time.UTC)
	signV4(req, nil, awsCreds{key: "AKIDEXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"}, "us-east-1", "iam", now)
	want := "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam/aws4_request, " +
		"SignedHeaders=content-type;host;x-amz-date, " +
		"Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"
	if got := req.Header.Get("Authorization"); got != want {
		t.Fatalf("\n got %s\nwant %s", got, want)
	}
}

func smServer(t *testing.T, secrets map[string]map[string]string) (*httptest.Server, *[]http.Header) {
	t.Helper()
	var hdrs []http.Header
	var mu sync.Mutex
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		hdrs = append(hdrs, r.Header.Clone())
		mu.Unlock()
		if r.Header.Get("X-Amz-Target") != "secretsmanager.GetSecretValue" {
			http.Error(w, `{"__type":"UnknownOperationException"}`, 400)
			return
		}
		var req struct{ SecretId, VersionStage string }
		json.NewDecoder(r.Body).Decode(&req)
		stages, ok := secrets[req.SecretId]
		if !ok {
			http.Error(w, `{"__type":"ResourceNotFoundException","message":"Secrets Manager can't find the specified secret."}`, 400)
			return
		}
		val, ok := stages[req.VersionStage]
		if !ok {
			http.Error(w, `{"__type":"ResourceNotFoundException","message":"no such stage"}`, 400)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"SecretString": val, "VersionId": "ver-" + req.VersionStage})
	}))
	t.Cleanup(srv.Close)
	return srv, &hdrs
}

func TestAWSReadsCurrentAndPreviousStagesAndSignsEveryCall(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1") // httptest servers are plain http on 127.0.0.1
	srv, hdrs := smServer(t, map[string]map[string]string{
		"prod/claims/db": {
			"AWSCURRENT":  `{"username":"u","password":"pw2","dsn":"postgres://u:pw2@db/claims"}`,
			"AWSPREVIOUS": `{"username":"u","password":"pw1","dsn":"postgres://u:pw1@db/claims"}`,
		},
		"prod/plain": {"AWSCURRENT": "just-a-token"},
	})
	a := &AWS{Region: "eu-west-1", Endpoint: srv.URL, AccessKeyID: "AKID", SecretAccessKey: "secret", SessionToken: "sess"}
	r := New(map[string]Backend{"awssm": a})
	s, err := r.Resolve(context.Background(), "awssm:prod/claims/db#dsn")
	if err != nil {
		t.Fatal(err)
	}
	if s.Value != "postgres://u:pw2@db/claims" || s.Previous != "postgres://u:pw1@db/claims" || s.Version != "ver-AWSCURRENT" {
		t.Fatalf("%+v", s)
	}
	for _, h := range *hdrs {
		auth := h.Get("Authorization")
		if !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 Credential=AKID/") || !strings.Contains(auth, "/eu-west-1/secretsmanager/aws4_request") ||
			!strings.Contains(auth, "SignedHeaders=content-type;host;x-amz-date;x-amz-security-token;x-amz-target") {
			t.Errorf("authorization %q", auth)
		}
		if h.Get("X-Amz-Security-Token") != "sess" || h.Get("X-Amz-Date") == "" {
			t.Errorf("headers %v", h)
		}
	}
	s, err = r.Resolve(context.Background(), "awssm:prod/plain")
	if err != nil || s.Value != "just-a-token" || s.Previous != "" {
		t.Fatalf("plain secret: %+v %v", s, err)
	}
	if _, err := r.Resolve(context.Background(), "awssm:prod/missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing: %v", err)
	}
	if _, err := r.Resolve(context.Background(), "awssm:prod/plain#field"); err == nil || !strings.Contains(err.Error(), "not a JSON secret") {
		t.Fatalf("key on a plain secret: %v", err)
	}
}

func TestAWSDiscoversContainerCredentials(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1") // httptest servers are plain http on 127.0.0.1
	creds := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "agent-token" {
			http.Error(w, "no", 401)
			return
		}
		json.NewEncoder(w).Encode(map[string]string{"AccessKeyId": "ASIA1", "SecretAccessKey": "s", "Token": "t",
			"Expiration": time.Now().Add(time.Hour).Format(time.RFC3339)})
	}))
	defer creds.Close()
	t.Setenv("AWS_CONTAINER_CREDENTIALS_FULL_URI", creds.URL)
	t.Setenv("AWS_CONTAINER_AUTHORIZATION_TOKEN", "agent-token")
	t.Setenv("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "")
	srv, hdrs := smServer(t, map[string]map[string]string{"x": {"AWSCURRENT": "v"}})
	a := &AWS{Region: "us-east-1", Endpoint: srv.URL}
	if s, err := New(map[string]Backend{"awssm": a}).Resolve(context.Background(), "awssm:x"); err != nil || s.Value != "v" {
		t.Fatalf("%+v %v", s, err)
	}
	if !strings.Contains((*hdrs)[0].Get("Authorization"), "Credential=ASIA1/") || (*hdrs)[0].Get("X-Amz-Security-Token") != "t" {
		t.Fatalf("discovered credentials not used: %v", (*hdrs)[0])
	}
}

// ---------------------------------------------------------------- Azure --

func TestAzureReadsTheSecretAndItsPreviousVersion(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1") // httptest servers are plain http on 127.0.0.1
	var tokens int
	auth := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		if r.URL.Path != "/tenant-1/oauth2/v2.0/token" || r.Form.Get("client_id") != "cid" || r.Form.Get("client_secret") != "csec" ||
			r.Form.Get("scope") != azureScope || r.Form.Get("grant_type") != "client_credentials" {
			http.Error(w, "bad token request", 400)
			return
		}
		tokens++
		json.NewEncoder(w).Encode(map[string]any{"access_token": "bearer-1", "expires_in": 3599})
	}))
	defer auth.Close()
	kv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer bearer-1" || r.URL.Query().Get("api-version") != "7.4" {
			http.Error(w, "unauthenticated", 401)
			return
		}
		sec := func(ver, val string, created int64, enabled bool) map[string]any {
			return map[string]any{"value": val, "id": "https://kv/secrets/claims-db-dsn/" + ver,
				"attributes": map[string]any{"enabled": enabled, "created": created}}
		}
		switch r.URL.Path {
		case "/secrets/claims-db-dsn", "/secrets/claims-db-dsn/":
			json.NewEncoder(w).Encode(sec("v3", "pw3", 300, true))
		case "/secrets/claims-db-dsn/versions":
			json.NewEncoder(w).Encode(map[string]any{"value": []any{
				sec("v1", "", 100, true), sec("v3", "", 300, true), sec("v2", "", 200, false), sec("v2b", "", 250, true),
			}})
		case "/secrets/claims-db-dsn/v2b":
			json.NewEncoder(w).Encode(sec("v2b", "pw2b", 250, true))
		case "/secrets/claims-db-dsn/v1":
			json.NewEncoder(w).Encode(sec("v1", "pw1", 100, true))
		default:
			http.Error(w, `{"error":{"code":"SecretNotFound"}}`, 404)
		}
	}))
	defer kv.Close()
	z := &Azure{TenantID: "tenant-1", ClientID: "cid", ClientSecret: "csec", AuthorityHost: auth.URL, VaultEndpoint: kv.URL}
	r := New(map[string]Backend{"azkv": z})
	s, err := r.Resolve(context.Background(), "azkv:claims-kv/claims-db-dsn")
	if err != nil {
		t.Fatal(err)
	}
	if s.Value != "pw3" || s.Version != "v3" || s.Previous != "pw2b" || s.PreviousVersion != "v2b" {
		t.Fatalf("the previous version should be the newest enabled one before current: %+v", s)
	}
	// A pinned version reads exactly that, with no previous.
	s, err = r.Resolve(context.Background(), "azkv:claims-kv/claims-db-dsn/v1")
	if err != nil || s.Value != "pw1" || s.Previous != "" {
		t.Fatalf("pinned: %+v %v", s, err)
	}
	if tokens != 1 {
		t.Fatalf("token fetched %d times", tokens)
	}
	if _, err := r.Resolve(context.Background(), "azkv:claims-kv/nope"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("missing: %v", err)
	}
}

func TestFromEnvConfiguresOnlyWhatTheEnvironmentNames(t *testing.T) {
	for _, k := range []string{"VAULT_ADDR", "AWS_REGION", "AWS_DEFAULT_REGION", "AZURE_TENANT_ID", "AZURE_CLIENT_ID", "IDENTITY_ENDPOINT", "AZURE_USE_MANAGED_IDENTITY"} {
		t.Setenv(k, "")
	}
	r := FromEnv()
	for _, s := range []string{"vault", "awssm", "azkv"} {
		if r.Configured(s) {
			t.Errorf("%s configured from an empty environment", s)
		}
	}
	t.Setenv("VAULT_ADDR", "http://vault:8200")
	t.Setenv("AWS_REGION", "eu-west-1")
	t.Setenv("AZURE_TENANT_ID", "t")
	r = FromEnv()
	for _, s := range []string{"env", "file", "vault", "awssm", "azkv"} {
		if !r.Configured(s) {
			t.Errorf("%s not configured", s)
		}
	}
}

// env:NAME reads NAME_FILE by default and refuses NAME unless the operator
// opted in, so a contract keeps its reference when the deployment moves the
// value into a file.
func TestEnvReferenceIsAFileByDefault(t *testing.T) {
	t.Setenv("ARTIO_ALLOW_ENV_SECRETS", "")
	t.Setenv("ARTIO_REQUIRE_SECRET_FILES", "")
	ctx := context.Background()

	t.Setenv("PATIENT_DSN", "postgres://u:pw@db/x")
	_, err := New(nil).Resolve(ctx, "env:PATIENT_DSN")
	if !errors.Is(err, secretenv.ErrEnvRefused) {
		t.Fatalf("default: err = %v, want ErrEnvRefused", err)
	}
	for _, want := range []string{"PATIENT_DSN_FILE", "-allow-env-secrets", "ARTIO_ALLOW_ENV_SECRETS=1"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("refusal %q does not name %q", err, want)
		}
	}
	if strings.Contains(err.Error(), "pw@") {
		t.Errorf("refusal carries the value: %q", err)
	}

	t.Setenv("ARTIO_ALLOW_ENV_SECRETS", "1")
	if s, err := New(nil).Resolve(ctx, "env:PATIENT_DSN"); err != nil || s.Value != "postgres://u:pw@db/x" {
		t.Fatalf("opted in: %+v %v", s, err)
	}

	t.Setenv("ARTIO_ALLOW_ENV_SECRETS", "")
	t.Setenv("PATIENT_DSN", "")
	dir := t.TempDir()
	p := filepath.Join(dir, "dsn")
	if err := os.WriteFile(p, []byte("postgres://u:filepw@db/x\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATIENT_DSN_FILE", p)
	if s, err := New(nil).Resolve(ctx, "env:PATIENT_DSN"); err != nil || s.Value != "postgres://u:filepw@db/x" {
		t.Fatalf("file: %+v %v", s, err)
	}
}
