package runner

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
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/reverse"
)

// Telemetry destinations: the OpenLineage collector, the Pushgateway and the
// OTLP collector.
//
// They are the customer's observability infrastructure, not Artio's own
// services, so they fall on the customer side of the boundary in artio-etl
// docs/adr/0004: plain http to them is the owner's choice and is allowed,
// warned once and recorded in run.json, never refused. What is Artio's own
// rule is checked strictly: the address is http or https and names a host,
// it carries no user info (a credential is never put in a URL), and a
// redirect is followed only to the same scheme, host and port, so nothing
// the run sends is replayed to another host.

const (
	transportTLS       = "tls"
	transportPlaintext = "plaintext"
)

// telemetryRecord is one telemetry destination the run was configured with,
// as run.json records it: the origin only (no path, query or user info),
// and whether what was sent there went over TLS or in plaintext.
type telemetryRecord struct {
	Kind      string `json:"kind"` // openlineage, pushgateway or otlp
	Origin    string `json:"origin"`
	Transport string `json:"transport"` // tls or plaintext
}

// telemetryWarnings is where plaintext warnings go; tests replace it.
var telemetryWarnings io.Writer = os.Stderr

var warnedTelemetry sync.Map

// checkTelemetry checks the run's telemetry settings before anything moves
// and returns what run.json records. A lineage collector or Pushgateway
// address that is malformed refuses the run, naming the setting and not
// echoing the address. The OTLP endpoint is recorded as configured; whether
// tracing is on is artio-obs' decision (trace.FromEnv), which also keeps a
// credential header off plain http to another host.
func checkTelemetry(opts Options) ([]telemetryRecord, error) {
	out := []telemetryRecord{}
	for _, s := range []struct{ kind, name, raw string }{
		{"openlineage", "-openlineage-url", opts.LineageURL},
		{"pushgateway", "-metrics-push", opts.MetricsPush},
	} {
		if strings.TrimSpace(s.raw) == "" {
			continue
		}
		rec, loopback, err := telemetryEndpoint(s.kind, s.name, s.raw)
		if err != nil {
			return nil, err
		}
		warnPlaintextTelemetry(s.name, rec, loopback)
		out = append(out, rec)
	}
	if name, raw := otlpEndpointFromEnv(); raw != "" {
		if rec, _, err := telemetryEndpoint("otlp", name, raw); err == nil {
			out = append(out, rec)
		}
	}
	return out, nil
}

// otlpEndpointFromEnv is the traces endpoint artio-obs' trace.FromEnv
// exports to, resolved from the same variables in the same order.
func otlpEndpointFromEnv() (name, raw string) {
	if strings.EqualFold(os.Getenv("OTEL_SDK_DISABLED"), "true") {
		return "", ""
	}
	if u := os.Getenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT"); u != "" {
		return "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", u
	}
	if base := os.Getenv("OTEL_EXPORTER_OTLP_ENDPOINT"); base != "" {
		return "OTEL_EXPORTER_OTLP_ENDPOINT", strings.TrimRight(base, "/") + "/v1/traces"
	}
	return "", ""
}

func telemetryEndpoint(kind, name, raw string) (telemetryRecord, bool, error) {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return telemetryRecord{}, false, fmt.Errorf("%s is not a URL", name)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "http" {
		return telemetryRecord{}, false, fmt.Errorf("%s has scheme %q; use https (or http)", name, u.Scheme)
	}
	if u.Hostname() == "" {
		return telemetryRecord{}, false, fmt.Errorf("%s names no host", name)
	}
	if u.User != nil {
		return telemetryRecord{}, false, fmt.Errorf("%s carries user info in the URL; a credential is never put in a URL", name)
	}
	rec := telemetryRecord{Kind: kind, Origin: scheme + "://" + u.Host, Transport: transportTLS}
	if scheme == "http" {
		rec.Transport = transportPlaintext
	}
	return rec, isLoopbackTelemetryHost(u.Hostname()), nil
}

func isLoopbackTelemetryHost(host string) bool {
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// warnPlaintextTelemetry says once per process and destination that what
// the run sends there is unencrypted on the network. Plain http to a
// loopback address never leaves the host and is not warned.
func warnPlaintextTelemetry(name string, rec telemetryRecord, loopback bool) {
	if rec.Transport != transportPlaintext || loopback {
		return
	}
	if _, done := warnedTelemetry.LoadOrStore(name+" "+rec.Origin, true); done {
		return
	}
	fmt.Fprintf(telemetryWarnings, "WARNING: %s is plain http to %s: what the run sends there is unencrypted on the network. Allowed (the destination is the customer's), and recorded in run.json.\n",
		name, rec.Origin)
}

// lineageClient is the OpenLineage client: the proxy rule every Artio HTTPS
// client follows (reverse.ProxyTransport) and redirects only to the same
// origin.
func lineageClient() (*http.Client, error) {
	tr, err := reverse.ProxyTransport()
	if err != nil {
		return nil, err
	}
	return &http.Client{Timeout: 15 * time.Second, Transport: tr, CheckRedirect: sameOriginRedirect}, nil
}

// sameOriginRedirect is a CheckRedirect that follows a redirect only when
// it keeps the scheme, host and port of the first request, so a 307/308 body
// is never replayed to another host or over a downgrade.
func sameOriginRedirect(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	if len(via) == 0 {
		return nil
	}
	from := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, from.Scheme) || telemetryOrigin(req.URL) != telemetryOrigin(from) {
		return fmt.Errorf("refused a redirect from %s://%s to %s://%s: a redirect is followed only to the same scheme, host and port",
			from.Scheme, from.Host, req.URL.Scheme, req.URL.Host)
	}
	return nil
}

func telemetryOrigin(u *url.URL) string {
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
