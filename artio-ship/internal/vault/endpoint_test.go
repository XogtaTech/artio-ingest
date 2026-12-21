package vault_test

import (
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/logging"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/vault"
)

// -vault-addr is https; plain http is refused to a remote host always, and
// to loopback unless the development exception is asked for.
func TestVaultAddrMustBeHTTPS(t *testing.T) {
	log, _ := logging.New("ERROR", "test", "")
	for _, tc := range []struct{ addr, allow, refused string }{
		{"https://vault.internal:8200", "", ""},
		{"http://vault.internal:8200", "1", "https only"},
		{"http://127.0.0.1:8200", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"http://127.0.0.1:8200", "1", ""},
		{"", "", "not a URL"},
	} {
		t.Setenv(vault.AllowLoopbackHTTPEnv, tc.allow)
		_, err := vault.NewClient(&config.Config{VaultAddr: tc.addr, VaultAuthMethod: config.VaultAuthToken}, log)
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%q refused: %v", tc.addr, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%q (allow %q): err = %v; want %q", tc.addr, tc.allow, err, tc.refused)
		}
	}
}
