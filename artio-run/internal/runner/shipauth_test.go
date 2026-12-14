package runner

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// fakeS3 is an S3-compatible store that accepts a PUT only when it is signed
// (AWS Signature Version 4) with the one key pair it knows, so an object that
// arrives proves the credential was used, not merely passed along.
type fakeS3 struct {
	keyID, secret string

	mu       sync.Mutex
	objects  []string
	rejected int
}

func (f *fakeS3) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	io.Copy(io.Discard, r.Body)
	if r.Method != http.MethodPut || !f.signedByUs(r) {
		f.mu.Lock()
		f.rejected++
		f.mu.Unlock()
		w.WriteHeader(http.StatusForbidden)
		io.WriteString(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>SignatureDoesNotMatch</Code><Message>no</Message></Error>`)
		return
	}
	f.mu.Lock()
	f.objects = append(f.objects, r.URL.Path)
	f.mu.Unlock()
	w.Header().Set("ETag", `"0"`)
}

// signedByUs recomputes the request's SigV4 signature with the known secret.
func (f *fakeS3) signedByUs(r *http.Request) bool {
	auth := r.Header.Get("Authorization")
	rest, ok := strings.CutPrefix(auth, "AWS4-HMAC-SHA256 ")
	if !ok {
		return false
	}
	parts := map[string]string{}
	for _, p := range strings.Split(rest, ",") {
		k, v, _ := strings.Cut(strings.TrimSpace(p), "=")
		parts[k] = v
	}
	scope := strings.SplitN(parts["Credential"], "/", 2)
	if len(scope) != 2 || scope[0] != f.keyID {
		return false
	}
	signed := strings.Split(parts["SignedHeaders"], ";")
	var hdrs strings.Builder
	for _, h := range signed {
		var v string
		switch h {
		case "host":
			v = r.Host
		case "content-length":
			v = strconv.FormatInt(r.ContentLength, 10)
		default:
			v = strings.Join(r.Header.Values(h), ",")
		}
		hdrs.WriteString(h + ":" + strings.Join(strings.Fields(v), " ") + "\n")
	}
	q := r.URL.Query()
	keys := make([]string, 0, len(q))
	for k := range q {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var query []string
	for _, k := range keys {
		for _, v := range q[k] {
			query = append(query, awsEscape(k)+"="+awsEscape(v))
		}
	}
	canonical := strings.Join([]string{r.Method, r.URL.EscapedPath(), strings.Join(query, "&"),
		hdrs.String(), parts["SignedHeaders"], r.Header.Get("X-Amz-Content-Sha256")}, "\n")
	sum := sha256.Sum256([]byte(canonical))
	toSign := "AWS4-HMAC-SHA256\n" + r.Header.Get("X-Amz-Date") + "\n" + scope[1] + "\n" + hex.EncodeToString(sum[:])
	key := []byte("AWS4" + f.secret)
	for _, s := range strings.Split(scope[1], "/") {
		key = hmacSHA256(key, s)
	}
	return hmac.Equal([]byte(hex.EncodeToString(hmacSHA256(key, toSign))), []byte(parts["Signature"]))
}

func hmacSHA256(key []byte, s string) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte(s))
	return m.Sum(nil)
}

func awsEscape(s string) string {
	return strings.ReplaceAll(url.QueryEscape(s), "+", "%20")
}

// buildArtioShip compiles this repository's artio-ship, the binary artio-run
// runs for the transfer step.
func buildArtioShip(t *testing.T) string {
	t.Helper()
	if testing.Short() {
		t.Skip("builds artio-ship")
	}
	src, err := filepath.Abs(filepath.Join("..", "..", "..", "artio-ship"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(src, "go.mod")); err != nil {
		t.Skipf("artio-ship is not beside artio-run here: %v", err)
	}
	out := filepath.Join(t.TempDir(), "artio-ship")
	if runtime.GOOS == "windows" {
		out += ".exe"
	}
	cmd := exec.Command("go", "build", "-o", out, "./cmd/artio-ship")
	cmd.Dir = src
	if b, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("building artio-ship: %v\n%s", err, b)
	}
	return out
}

// A contract whose transfer.auth_ref is not a Vault path reaches artio-ship
// as CLOUDCOPY_AUTH_FILE, and artio-ship signs its uploads with it. Before,
// artio-run set the variable and artio-ship never read it.
func TestANonVaultAuthRefIsTheCredentialArtioShipUses(t *testing.T) {
	ship := buildArtioShip(t)
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv("CLOUDCOPY_AUTH", "")
	t.Setenv("CLOUDCOPY_AUTH_FILE", "")
	contract.SetResolver(nil)
	t.Cleanup(func() { contract.SetResolver(nil) })

	store := &fakeS3{keyID: "AKIDARTIOSHIPTEST", secret: "ship-test-secret"}
	srv := httptest.NewServer(store)
	defer srv.Close()

	dir := t.TempDir()
	src := filepath.Join(dir, "out")
	os.MkdirAll(src, 0o750)
	os.WriteFile(filepath.Join(src, "part-0.parquet"), []byte("PAR1 rows PAR1"), 0o640)

	transfer := func(secret string, extra ...string) error {
		credFile := filepath.Join(t.TempDir(), "transfer-cred.json")
		set := `{"s3_access_key_id":"AKIDARTIOSHIPTEST","s3_secret_access_key":"` + secret +
			`","s3_endpoint":"` + srv.URL + `"}`
		if err := os.WriteFile(credFile, []byte(set), 0o600); err != nil {
			t.Fatal(err)
		}
		c := &contract.Contract{Name: "customer", Transfer: &contract.Transfer{
			Provider: "s3compat", Bucket: "landing", DestPath: "customer",
			Backend: "native", AuthRef: "file:" + credFile,
		}}
		runDir := t.TempDir()
		argv, env, err := transferArgv(c, src, runDir, "run1")
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(strings.Join(argv, " "), secret) {
			t.Fatalf("the credential is on artio-ship's command line: %v", argv)
		}
		argv = append(argv, extra...)
		opts := Options{Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Tracer: trace.New("test", nil)}
		return execStep(context.Background(), opts, &runManifest{}, nil, "transfer", ship, argv, env)
	}

	if err := transfer("ship-test-secret"); err != nil {
		t.Fatalf("transfer with the contract's credential: %v", err)
	}
	store.mu.Lock()
	got := strings.Join(store.objects, " ")
	store.mu.Unlock()
	if !strings.Contains(got, "/landing/customer/part-0.parquet") || !strings.Contains(got, "/landing/_manifests/manifest_run1.json") {
		t.Fatalf("the store received %q, want the data file and the manifest", got)
	}

	// The store does check the signature: the wrong secret lands nothing.
	store.mu.Lock()
	store.objects, store.rejected = nil, 0
	store.mu.Unlock()
	if err := transfer("not-the-secret", "--max-retries", "0"); err == nil {
		t.Fatal("a transfer signed with the wrong secret succeeded")
	}
	store.mu.Lock()
	defer store.mu.Unlock()
	if len(store.objects) != 0 || store.rejected == 0 {
		t.Fatalf("wrong secret: stored %v, rejected %d", store.objects, store.rejected)
	}
}

// An auth_ref artio-ship could not use stops the run at preflight, before
// the extract, rather than at the transfer.
func TestATransferCredentialArtioShipCannotUseFailsPreflight(t *testing.T) {
	t.Setenv(secretenv.AllowEnvVar, "")
	contract.SetResolver(nil)
	t.Cleanup(func() { contract.SetResolver(nil) })
	p := filepath.Join(t.TempDir(), "key")
	os.WriteFile(p, []byte("only-a-secret-key\n"), 0o600)

	c := testContract(contract.FlowTransferIngest, "")
	c.Transfer = &contract.Transfer{Provider: "s3compat", Bucket: "landing", AuthRef: "file:" + p}
	err := preflightTransfer(c)
	if err == nil || !strings.Contains(err.Error(), "JSON object") {
		t.Fatalf("err = %v, want a refusal asking for a credential set", err)
	}
	if strings.Contains(err.Error(), "only-a-secret-key") {
		t.Fatalf("the refusal repeats the credential: %v", err)
	}

	// For azure a bare value is the SAS token.
	c.Transfer.Provider = "azure"
	if err := preflightTransfer(c); err != nil {
		t.Fatalf("azure SAS token: %v", err)
	}
	// A whole Vault secret is artio-ship's to read; nothing to check here.
	c.Transfer.AuthRef = "vault:secret/data/transfer"
	if err := preflightTransfer(c); err != nil {
		t.Fatalf("vault passthrough: %v", err)
	}
}
