package unity

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

// ARTIO_UNITY_HOST is where the bearer, and a service principal's
// client_secret, are sent. A prefix check ("starts with https://") let all of
// these through; each would send the credential somewhere other than a
// workspace's own https origin.
func TestUnityHostIsValidatedExactly(t *testing.T) {
	t.Setenv("ARTIO_UNITY_TOKEN", "tok")
	t.Setenv("ARTIO_UNITY_ALLOW_PORT", "")
	for _, host := range []string{
		"https://user:pass@w.cloud.databricks.com",    // userinfo
		"https://w.cloud.databricks.com@evil.example", // userinfo hiding the real host
		"https://w.cloud.databricks.com/x",            // a path
		"https://w.cloud.databricks.com/?x=1",         // a query
		"https://w.cloud.databricks.com#f",            // a fragment
		"https://w.cloud.databricks.com:8443",         // a port, not allowed
		"https://169.254.169.254",                     // instance metadata
		"https://[fd00:ec2::254]",                     // instance metadata (IPv6)
		"https://metadata.google.internal",            // instance metadata (name)
		"https://[fe80::1]",                           // link-local
		"https://2852039166",                          // 169.254.169.254, decimal
		"https://0xa9fea9fe",                          // 169.254.169.254, hex
		"https://",                                    // no host
		"HTTPS://w.cloud.databricks.com/api/2.0",      // a path, any case
		"https:w.cloud.databricks.com",                // opaque
	} {
		t.Setenv("ARTIO_UNITY_HOST", host)
		if cfg, _, err := ConfigFromEnv(); err == nil {
			t.Errorf("%q was accepted (as %q)", host, cfg.Host)
		} else if !strings.Contains(err.Error(), "ARTIO_UNITY_HOST") {
			t.Errorf("%q: the error does not name ARTIO_UNITY_HOST: %v", host, err)
		}
	}
}

func TestUnityHostAcceptsAWorkspaceOrigin(t *testing.T) {
	t.Setenv("ARTIO_UNITY_TOKEN", "tok")
	t.Setenv("ARTIO_UNITY_ALLOW_PORT", "")
	for host, want := range map[string]string{
		"https://w.cloud.databricks.com":      "https://w.cloud.databricks.com",
		"https://w.cloud.databricks.com/":     "https://w.cloud.databricks.com",
		"https://W.Cloud.Databricks.com:443":  "https://w.cloud.databricks.com:443",
		"https://adb-1.2.azuredatabricks.net": "https://adb-1.2.azuredatabricks.net",
	} {
		t.Setenv("ARTIO_UNITY_HOST", host)
		cfg, ok, err := ConfigFromEnv()
		if err != nil || !ok {
			t.Fatalf("%q: ok=%v err=%v", host, ok, err)
		}
		if cfg.Host != want {
			t.Fatalf("%q became %q, want %q", host, cfg.Host, want)
		}
	}
	// A non-default port is the operator's explicit choice.
	t.Setenv("ARTIO_UNITY_ALLOW_PORT", "1")
	t.Setenv("ARTIO_UNITY_HOST", "https://unity.internal.example:8443")
	if cfg, _, err := ConfigFromEnv(); err != nil || cfg.Host != "https://unity.internal.example:8443" {
		t.Fatalf("an allowed port: host=%q err=%v", cfg.Host, err)
	}
}

// The redirect half of B-03 (fixed in #94): besides another host, a redirect
// to the same host over plaintext, or to another port, is refused.
func TestRedirectDowngradeIsRefused(t *testing.T) {
	from, _ := url.Parse("https://w.cloud.databricks.com/oidc/v1/token")
	for _, to := range []string{
		"http://w.cloud.databricks.com/oidc/v1/token",
		"https://w.cloud.databricks.com:8443/oidc/v1/token",
		"https://evil.example/oidc/v1/token",
	} {
		u, _ := url.Parse(to)
		if err := sameOrigin(&http.Request{URL: u}, []*http.Request{{URL: from}}); err == nil {
			t.Errorf("a redirect to %s was followed", to)
		}
	}
	same, _ := url.Parse("https://w.cloud.databricks.com:443/api/2.1/x")
	if err := sameOrigin(&http.Request{URL: same}, []*http.Request{{URL: from}}); err != nil {
		t.Errorf("a same-origin redirect was refused: %v", err)
	}
}
