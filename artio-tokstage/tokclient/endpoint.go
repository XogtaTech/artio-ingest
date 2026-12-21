package tokclient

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
// A redirect is followed only to the same scheme, host and port: a request
// to an Artio service carries a token in a header (X-Vault-Token, a bearer)
// or in its body (a login), and Go's client replays custom headers and a
// 307/308 body to wherever a redirect points.
//
// The same rule is in artio-secrets, artio-ship, artio-run, artio-extract,
// artio-tokstage (tokclient) and artio-ingest-api (endpoints.py), kept
// identical.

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

// SameOrigin is an http.Client CheckRedirect for Artio's own links: a
// redirect is followed only when it keeps the scheme, host and port of the
// request it came from, so neither a downgrade to http nor a hop to another
// host (https or not) ever sees the request's headers or body. Anything else
// is refused, naming both ends.
func SameOrigin(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	if len(via) == 0 {
		return nil
	}
	from := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, from.Scheme) || originHostPort(req.URL) != originHostPort(from) {
		return fmt.Errorf("refused a redirect from %s://%s to %s://%s: a link to an Artio service follows a redirect only to the same scheme, host and port",
			from.Scheme, from.Host, req.URL.Scheme, req.URL.Host)
	}
	return nil
}

// originHostPort is u's host and port, lower case, with the scheme's
// default port filled in, so https://h and https://h:443 are one origin.
func originHostPort(u *url.URL) string {
	port := u.Port()
	if port == "" {
		switch strings.ToLower(u.Scheme) {
		case "https":
			port = "443"
		case "http":
			port = "80"
		}
	}
	return net.JoinHostPort(strings.ToLower(u.Hostname()), port)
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
