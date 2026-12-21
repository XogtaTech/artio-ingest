package tokclient

import (
	"strings"
	"testing"
)

// New itself refuses a vault endpoint that would carry values and the bearer
// in clear: remote http always, loopback http unless
// ARTIO_ALLOW_LOOPBACK_HTTP=1. A program that forgets to check cannot build
// such a client.
func TestNewRefusesAPlainHTTPVault(t *testing.T) {
	for _, tc := range []struct {
		endpoint, allow, refused string // refused: fragment, "" for accepted
	}{
		{"http://vault.internal:8443", "1", "https only"},
		{"http://10.0.0.5:8443", "1", "https only"},
		{"http://127.0.0.1.attacker.example:8443", "1", "https only"},
		{"http://127.0.0.1:8443", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"ftp://vault.internal", "1", `scheme "ftp"`},
		{"https://vault.internal:8443", "", ""},
		{"http://127.0.0.1:8443", "1", ""},
	} {
		t.Setenv(AllowLoopbackHTTPEnv, tc.allow)
		_, err := New(Options{Endpoint: tc.endpoint, Auth: "bearer-x"})
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%s (allow %q) refused: %v", tc.endpoint, tc.allow, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%s (allow %q): err = %v; want %q", tc.endpoint, tc.allow, err, tc.refused)
		}
	}
}
