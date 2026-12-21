package main

import (
	"strings"
	"testing"
)

// The tokenisation links carry the values being protected: https, or plain
// http to loopback only when ARTIO_ALLOW_LOOPBACK_HTTP=1 asks for it. A
// remote http vault used to be accepted silently, with no TLS at all.
func TestVaultLinksAreHTTPSOrDeclaredLoopback(t *testing.T) {
	t.Setenv(VaultCAEnv, "")
	t.Setenv(VaultCertEnv, "")
	t.Setenv(VaultKeyEnv, "")
	for _, tc := range []struct{ uri, allow, refused string }{
		{"http://custody.internal:8443", "1", "https only"},
		{"http://10.1.2.3:8443", "1", "https only"},
		{"http://127.0.0.1:8443", "", "ARTIO_ALLOW_LOOPBACK_HTTP=1"},
		{"http://127.0.0.1:8443", "1", ""},
		{"https://custody.internal:8443", "", "must name the estate CA"}, // https is taken, then needs its CA
		{"custody.internal:8443", "1", ""},
	} {
		t.Setenv(AllowLoopbackHTTPEnv, tc.allow)
		_, err := estateTLS(VaultURIEnv, tc.uri, VaultCAEnv, VaultCertEnv, VaultKeyEnv)
		if tc.uri == "custody.internal:8443" {
			if err == nil {
				t.Errorf("%q accepted", tc.uri)
			}
			continue
		}
		switch {
		case tc.refused == "" && err != nil:
			t.Errorf("%s refused: %v", tc.uri, err)
		case tc.refused != "" && (err == nil || !strings.Contains(err.Error(), tc.refused)):
			t.Errorf("%s (allow %q): err = %v; want %q", tc.uri, tc.allow, err, tc.refused)
		}
	}

	// And through the stage: a remote http keyring stops the run.
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(VaultURIEnv, "")
	t.Setenv(KeyringURIEnv, "http://keyring.internal:8080")
	spec := `[{"name":"e","class":"pii","mode":"encrypt","subject_column":"pid","subject_type":"patient","determinism":"none"}]`
	if _, err := buildStage(spec, "d", 2, 2, 2, 0); err == nil || !strings.Contains(err.Error(), KeyringURIEnv) {
		t.Fatalf("buildStage with a remote http keyring: err = %v", err)
	}
}
