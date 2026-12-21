package reverse

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
)

// Artio's links to its own services (a Vault, Custody, Keyring, Orchestra)
// are https, with the certificate and the host name verified. Plain http is
// refused, with one exception for a single-host development environment:
// http to a loopback address (127.0.0.0/8, ::1, localhost) when
// ARTIO_ALLOW_LOOPBACK_HTTP=1 is set, said on stderr every time it is used.
// A redirect never takes a request from https to http.
//
// The same rule is in artio-secrets, artio-ship, artio-run, artio-extract
// and artio-ingest-api (endpoints.py), kept identical.

// AllowLoopbackHTTPEnv permits plain http to a loopback address, for
// development on one host.
const AllowLoopbackHTTPEnv = "ARTIO_ALLOW_LOOPBACK_HTTP"

// CheckArtioEndpoint refuses a link to an Artio service that is not https,
// unless it is http to a loopback address with AllowLoopbackHTTPEnv set.
// name is what the operator set (an environment variable or a flag).
func CheckArtioEndpoint(name, raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" {
		return fmt.Errorf("%s is not a URL; give https://host[:port]", name)
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return nil
	case "http":
		host := u.Hostname()
		if !isLoopbackHost(host) {
			return fmt.Errorf("%s is http:// to %s: Artio's services are reached over https only, certificate and host name verified; use https", name, host)
		}
		if !allowLoopbackHTTP() {
			return fmt.Errorf("%s is http:// to the loopback address %s: plain http is refused unless %s=1 is set, for development on one host; use https", name, host, AllowLoopbackHTTPEnv)
		}
		warnLoopbackHTTP(name, u.Host)
		return nil
	}
	return fmt.Errorf("%s has scheme %q; use https", name, u.Scheme)
}

// NoDowngrade is an http.Client CheckRedirect: a redirect may not take a
// request from https to http, nor to plain http the rule above refuses.
func NoDowngrade(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	if strings.EqualFold(req.URL.Scheme, "https") {
		return nil
	}
	if len(via) > 0 && strings.EqualFold(via[0].URL.Scheme, "https") {
		return fmt.Errorf("refused a redirect from https to %s://%s", req.URL.Scheme, req.URL.Host)
	}
	return CheckArtioEndpoint("a redirect", req.URL.String())
}

func allowLoopbackHTTP() bool {
	v := strings.TrimSpace(os.Getenv(AllowLoopbackHTTPEnv))
	return v == "1" || strings.EqualFold(v, "true")
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

var warnedLoopback sync.Map

func warnLoopbackHTTP(name, host string) {
	if _, done := warnedLoopback.LoadOrStore(name+" "+host, true); done {
		return
	}
	fmt.Fprintf(os.Stderr, "WARNING: %s is plain http to %s (%s=1): traffic to it is unencrypted. Development on one host only.\n",
		name, host, AllowLoopbackHTTPEnv)
}
