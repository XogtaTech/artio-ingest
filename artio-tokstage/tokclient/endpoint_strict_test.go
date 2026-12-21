package tokclient

import (
	"strings"
	"testing"
)

// An endpoint of Artio's own is scheme://host[:port][/path] and nothing more.
// Every copy of this rule refuses the same things (pentest B-08: some copies
// accepted user info, a query or a metadata address): a credential is never
// put in a URL, a query or fragment is never part of an address, and a
// link-local or cloud-metadata address, or a number a resolver may read as
// one, is never where an Artio service lives.
func TestArtioEndpointIsStrict(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	for raw, why := range map[string]string{
		"https://user:pass@vault.internal:8200":            "user info",
		"https://vault.internal@evil.example":              "user info",
		"http://user@127.0.0.1:8200":                       "user info",
		"https://vault.internal:8200/?token=x":             "query",
		"https://vault.internal:8200/v1?":                  "query",
		"https://vault.internal:8200/#x":                   "fragment",
		"https://169.254.169.254/latest":                   "link-local",
		"https://[fe80::1]:8200":                           "link-local",
		"https://[::ffff:169.254.169.254]":                 "link-local",
		"https://[fd00:ec2::254]":                          "metadata",
		"https://[fd00:ec2::23]":                           "metadata",
		"https://metadata.google.internal/computeMetadata": "metadata",
		"https://METADATA.GOOGLE.INTERNAL.":                "metadata",
		"https://2852039166":                               "number",
		"https://0xa9fea9fe":                               "number",
		"https://0251.0376.0251.0376":                      "number",
		"https:vault.internal":                             "not a URL",
	} {
		err := CheckArtioEndpoint("VAULT_ADDR", raw)
		if err == nil {
			t.Errorf("%q was accepted; want it refused (%s)", raw, why)
			continue
		}
		if !strings.Contains(err.Error(), why) {
			t.Errorf("%q: error %q does not say %q", raw, err, why)
		}
		if strings.Contains(err.Error(), "pass") || strings.Contains(err.Error(), "token=x") {
			t.Errorf("%q: the error echoes the URL's secret part: %v", raw, err)
		}
	}
	for _, raw := range []string{
		"https://vault.internal:8200",
		"https://vault.internal:8200/",
		"https://custody.example.com/api",
		"https://10.0.0.5:8443",
		"https://[2001:db8::1]:8200",
		"http://127.0.0.1:8200",
		"http://localhost:8200",
	} {
		if err := CheckArtioEndpoint("VAULT_ADDR", raw); err != nil {
			t.Errorf("%q was refused: %v", raw, err)
		}
	}
}
