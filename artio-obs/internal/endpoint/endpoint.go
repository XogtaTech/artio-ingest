// Package endpoint checks the URL of a telemetry destination: an OTLP
// collector or a Prometheus Pushgateway.
//
// Both are the customer's observability infrastructure, not Artio's own
// services, so they fall on the customer side of the boundary in artio-etl
// docs/adr/0004: plain http is the owner's choice and is allowed, warned
// once per process and recorded, never refused. What is Artio's own rule is
// what Artio does with a credential it holds: a credential is never put in
// the URL and never sent over plain http to anything but a loopback
// address, and a redirect is followed only to the same scheme, host and
// port, so neither a header nor a body is replayed to another host.
package endpoint

import (
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
)

// Transport values, as the run evidence records a delivery's transport.
const (
	TLS       = "tls"
	Plaintext = "plaintext"
)

// Endpoint is a checked destination.
type Endpoint struct {
	// Origin is scheme://host[:port], with no path, query or user info: what
	// a log line or a record may show.
	Origin string
	// Transport is TLS for https and Plaintext for http.
	Transport string
	// Loopback is true when the host is a loopback address or localhost, so
	// plain http to it never leaves the host.
	Loopback bool
}

// Check parses raw, the value of the setting called name. The scheme must be
// http or https and a host must be present; user info in the URL is refused
// (a credential is never put in a URL). credential says whether the request
// will carry one (an Authorization header, an API key): then plain http is
// refused unless the host is a loopback address. Neither the URL nor any
// credential is echoed in an error.
func Check(name, raw string, credential bool) (Endpoint, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return Endpoint{}, fmt.Errorf("%s is not a URL", name)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return Endpoint{}, fmt.Errorf("%s has scheme %q; use https (or http)", name, u.Scheme)
	}
	if u.Hostname() == "" {
		return Endpoint{}, fmt.Errorf("%s names no host", name)
	}
	if u.User != nil {
		return Endpoint{}, fmt.Errorf("%s carries user info in the URL; a credential is never put in a URL: send it as a header from a _FILE variable", name)
	}
	ep := Endpoint{
		Origin:    scheme + "://" + u.Host,
		Transport: TLS,
		Loopback:  IsLoopbackHost(u.Hostname()),
	}
	if scheme == "http" {
		ep.Transport = Plaintext
		if credential && !ep.Loopback {
			return Endpoint{}, fmt.Errorf("%s is plain http to %s and the request carries a credential: a credential is sent over http only to a loopback address; use https", name, u.Host)
		}
	}
	return ep, nil
}

// WithoutURL drops the URL a *url.Error carries and keeps what went wrong.
// http.Client.Do wraps every transport failure in one, naming the request
// URL whole — the endpoint's path and query included — so an error that
// already names ep.Origin passes the client's error through this first.
func WithoutURL(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) {
		return ue.Err
	}
	return err
}

// IsLoopbackHost reports whether host is localhost or a loopback address.
func IsLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

var warned sync.Map

// Stderr is where WarnPlaintext writes; tests replace it.
var Stderr io.Writer = os.Stderr

// WarnPlaintext says once per process and destination that what name sends
// goes over plain http to a host other than this one. Plain http to a
// loopback address does not leave the host and is not warned.
func WarnPlaintext(name string, ep Endpoint) {
	if ep.Transport != Plaintext || ep.Loopback {
		return
	}
	if _, done := warned.LoadOrStore(name+" "+ep.Origin, true); done {
		return
	}
	fmt.Fprintf(Stderr, "WARNING: %s is plain http to %s: what is sent there is unencrypted on the network. Allowed (the destination is the customer's), and recorded.\n",
		name, ep.Origin)
}

// SameOrigin is an http.Client CheckRedirect: a redirect is followed only
// when it keeps the scheme, host and port of the first request, so a header
// or a 307/308 body is never replayed to another host or over a downgrade.
func SameOrigin(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	if len(via) == 0 {
		return nil
	}
	from := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, from.Scheme) || originHostPort(req.URL) != originHostPort(from) {
		return fmt.Errorf("refused a redirect from %s://%s to %s://%s: a redirect is followed only to the same scheme, host and port",
			from.Scheme, from.Host, req.URL.Scheme, req.URL.Host)
	}
	return nil
}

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
