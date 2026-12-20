package secrets

import (
	"errors"
	"net/http"
	"testing"
)

// The Vault's certificate and name are always verified. VAULT_SKIP_VERIFY
// cannot turn that off: true is refused (not ignored), "false" or unset is
// fine, and a value that is not a boolean fails every request instead of
// being guessed at.
func TestVaultSkipVerifyIsRefused(t *testing.T) {
	for _, c := range []struct {
		val     string
		refused bool
		fails   bool
	}{
		{"", false, false}, {"false", false, false}, {"0", false, false},
		{"true", true, true}, {"1", true, true}, {"TRUE", true, true},
		{"yes", false, true},
	} {
		t.Setenv("VAULT_ADDR", "https://127.0.0.1:1")
		t.Setenv("VAULT_SKIP_VERIFY", c.val)
		v := VaultFromEnv()
		cl, err := v.httpClient()
		if (err != nil) != c.fails {
			t.Errorf("%q: httpClient error = %v, want error %v", c.val, err, c.fails)
		}
		if errors.Is(err, errSkipVerify) != c.refused {
			t.Errorf("%q: refused = %v, want %v (%v)", c.val, errors.Is(err, errSkipVerify), c.refused, err)
		}
		if err == nil {
			if tr, ok := cl.Transport.(*http.Transport); !ok || tr.TLSClientConfig == nil || tr.TLSClientConfig.InsecureSkipVerify {
				t.Errorf("%q: the client does not verify the Vault's certificate", c.val)
			}
		}
	}
}
