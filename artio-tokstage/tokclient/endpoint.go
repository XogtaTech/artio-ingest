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
//
// The address itself is held to scheme://host[:port][/path]: user info is
// refused (a credential is never put in a URL, and user info can hide the
// host: https://vault@evil), so are a query and a fragment, and so is a host
// no Artio service lives at — a link-local or cloud-metadata address, or a
// number a resolver may read as one (2852039166 is 169.254.169.254). No error
// echoes the URL's user info or query.
func CheckArtioEndpoint(name, raw string) error {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Host == "" || u.Opaque != "" {
		return fmt.Errorf("%s is not a URL; give https://host[:port]", name)
	}
	if u.User != nil {
		return fmt.Errorf("%s carries user info in the URL; a credential is never put in a URL, and user info can hide the real host; give https://host[:port]", name)
	}
	if u.RawQuery != "" || u.ForceQuery {
		return fmt.Errorf("%s has a query; an Artio endpoint is https://host[:port][/path]", name)
	}
	if u.Fragment != "" || strings.Contains(raw, "#") {
		return fmt.Errorf("%s has a fragment; an Artio endpoint is https://host[:port][/path]", name)
	}
	if why := notAnArtioHost(u.Hostname()); why != "" {
		return fmt.Errorf("%s points at %s, %s: no Artio service lives there", name, u.Hostname(), why)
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

// endpointMetadataIPs are cloud instance-metadata addresses outside
// 169.254.0.0/16 (AWS's IPv6 endpoints).
var endpointMetadataIPs = []net.IP{net.ParseIP("fd00:ec2::254"), net.ParseIP("fd00:ec2::23")}

// notAnArtioHost says why host cannot be an Artio service, or "" when it can.
func notAnArtioHost(host string) string {
	h := strings.TrimSuffix(strings.ToLower(host), ".")
	if h == "metadata.google.internal" || h == "metadata" {
		return "a cloud metadata service"
	}
	if ip := net.ParseIP(h); ip != nil {
		if ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast() {
			return "a link-local address (where cloud instance metadata lives)"
		}
		for _, m := range endpointMetadataIPs {
			if ip.Equal(m) {
				return "a cloud metadata address"
			}
		}
		return ""
	}
	// Not an address Go parses, but one inet_aton would: a last label that is
	// all digits, or 0x-prefixed (2852039166, 0xa9fea9fe, 0251.0376.0251.0376).
	last := h[strings.LastIndex(h, ".")+1:]
	if strings.HasPrefix(last, "0x") {
		return "a number some resolvers read as an IP address"
	}
	if last != "" && strings.Trim(last, "0123456789") == "" {
		return "a number some resolvers read as an IP address"
	}
	return ""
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
