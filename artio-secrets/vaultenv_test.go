package secrets

import "testing"

// VAULT_SKIP_VERIFY is a boolean: "false" keeps verification on, and a value
// that is not a boolean fails every request instead of being guessed at.
func TestVaultFromEnvSkipVerify(t *testing.T) {
	for _, c := range []struct {
		val      string
		insecure bool
		fails    bool
	}{
		{"", false, false}, {"false", false, false}, {"0", false, false},
		{"true", true, false}, {"1", true, false},
		{"yes", false, true},
	} {
		t.Setenv("VAULT_ADDR", "https://127.0.0.1:1")
		t.Setenv("VAULT_SKIP_VERIFY", c.val)
		v := VaultFromEnv()
		if v.InsecureSkipVerify != c.insecure {
			t.Errorf("%q: InsecureSkipVerify = %v, want %v", c.val, v.InsecureSkipVerify, c.insecure)
		}
		_, err := v.httpClient()
		if (err != nil) != c.fails {
			t.Errorf("%q: httpClient error = %v, want error %v", c.val, err, c.fails)
		}
	}
}
