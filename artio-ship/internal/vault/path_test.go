package vault_test

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// The secret path names a KV secret, and cannot name anything else.
//
// It reaches this process from a contract. artio-run reads transfer.auth_ref,
// strips the "vault:" scheme and hands the rest to --vault-secret-path
// verbatim (runner.go), and the client built the request URL by writing
//
//	c.cfg.VaultAddr + "/v1/" + path
//
// so whatever the contract said landed inside a URL unchecked. A path of
// "../v1/sys/policy" leaves the KV mount; one carrying "?" or "#" appends a
// query or a fragment; one that is itself a URL walks off the host.
//
// The people who write contracts and the people who write Vault policy are not
// the same people. A contract is an ordinary file in an ordinary repository,
// and the token this process logs in with holds whatever policy the deployment
// gave it — usually more than one secret. Leaving the path unchecked let a
// contract author choose which of them to read.
//
// Vault policy still decides what the token may read, and that is the control
// that matters for "a different secret in the same mount": this check cannot
// and does not replace it. What it does is keep the request a KV read of the
// path the operator's mount layout allows, rather than an arbitrary call to
// the Vault API of the deployment's choosing.

// recorder answers nothing and remembers the path it was asked for.
type recorder struct{ got string }

func (r *recorder) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	r.got = req.URL.Path
	w.WriteHeader(http.StatusNotFound)
}

func askFor(t *testing.T, path string) (asked string, err error) {
	t.Helper()
	rec := &recorder{}
	t.Setenv(vault.AllowLoopbackHTTPEnv, "1") // the test Vault is plain http on loopback
	srv := httptest.NewServer(rec)
	defer srv.Close()

	cfg := &config.Config{
		VaultAddr:       srv.URL,
		VaultAuthMethod: config.VaultAuthToken,
		VaultToken:      []byte(mockToken),
		VaultSecretPath: path,
		AuthMethod:      "sas",
	}
	log, _ := logging.New("ERROR", "test", "")
	c, err := vault.NewClient(cfg, log)
	if err != nil {
		t.Fatal(err)
	}
	if err := c.Login(); err != nil {
		t.Fatal(err)
	}
	_, err = c.FetchRawSecret()

	return rec.got, err
}

func TestASecretPathCannotLeaveTheMountItNames(t *testing.T) {
	for _, tc := range []struct {
		name string
		path string
	}{
		{"parent traversal", "secret/data/../../sys/policy"},
		{"leading traversal", "../v1/sys/policy"},
		{"query appended", "secret/data/app?version=1"},
		{"fragment appended", "secret/data/app#x"},
		{"absolute url", "https://attacker.example/v1/secret/data/app"},
		{"scheme relative", "//attacker.example/v1/secret/data/app"},
		{"leading slash", "/sys/policy"},
		{"newline", "secret/data/app\nX-Vault-Token: stolen"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			asked, err := askFor(t, tc.path)
			if err == nil {
				t.Fatalf("%q was accepted; a contract chooses this string", tc.path)
			}
			// Refused before the request, so nothing reached the server at all.
			if asked != "" {
				t.Errorf("%q was refused but the request had already gone to %q",
					tc.path, asked)
			}
			if !strings.Contains(err.Error(), "secret path") {
				t.Errorf("refusal does not say what was wrong: %v", err)
			}
		})
	}
}

// The positive half: an ordinary KV v2 path is still read, unchanged.
//
// Without this a validator that refused everything would pass the test above,
// and the refusal message would be the only thing the tool ever did.
func TestAnOrdinaryKVPathIsReadUnchanged(t *testing.T) {
	asked, _ := askFor(t, secretPath)

	if asked != "/v1/"+secretPath {
		t.Errorf("asked Vault for %q, want %q", asked, "/v1/"+secretPath)
	}
}
