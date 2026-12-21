package trace

import (
	"bytes"
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-obs/internal/endpoint"
)

func captureWarnings(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	old := endpoint.Stderr
	endpoint.Stderr = &buf
	t.Cleanup(func() { endpoint.Stderr = old })
	return &buf
}

// A credential header is never sent over plain http to a host other than
// this one: tracing stays off with the reason, and the credential is not in
// it.
func TestACredentialIsNotSentOverHTTPToAnotherHost(t *testing.T) {
	headerEnv(t, "http://collector.example:4318")
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20sekrit-123"))
	p, err := FromEnv("svc")
	if err == nil || p.Enabled() {
		t.Fatalf("enabled=%v err=%v, want tracing off with a refusal", p.Enabled(), err)
	}
	if !strings.Contains(err.Error(), "OTEL_EXPORTER_OTLP_ENDPOINT is plain http") || strings.Contains(err.Error(), "sekrit") {
		t.Fatalf("err = %v", err)
	}

	// The same rule holds for an exporter built directly.
	o := &OTLP{URL: "http://collector.example:4318/v1/traces", Headers: map[string]string{"api-key": "sekrit-123"}}
	_, s := New("svc", nil).Start(context.Background(), "op", KindInternal)
	s.End()
	if err := o.Export(context.Background(), []*Span{s}); err == nil || !strings.Contains(err.Error(), "plain http") {
		t.Fatalf("direct export: err = %v", err)
	}
}

// Plain http without a credential is the customer's choice: allowed, and
// warned once naming the origin, never the path.
func TestPlainHTTPToAnotherHostIsAllowedAndWarned(t *testing.T) {
	warn := captureWarnings(t)
	headerEnv(t, "http://warned.example:4318/secret-path")
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS", "x-scope-orgid=tenant1")
	p, err := FromEnv("svc")
	if err != nil || !p.Enabled() {
		t.Fatalf("enabled=%v err=%v", p.Enabled(), err)
	}
	if _, err := FromEnv("svc"); err != nil {
		t.Fatal(err)
	}
	w := warn.String()
	if strings.Count(w, "WARNING") != 1 || !strings.Contains(w, "plain http to http://warned.example:4318") || strings.Contains(w, "secret-path") {
		t.Fatalf("warning = %q, want one naming the origin only", w)
	}
}

// Plain http to a loopback collector (an agent on the host) carries the
// credential and is not warned.
func TestLoopbackHTTPCarriesTheCredential(t *testing.T) {
	warn := captureWarnings(t)
	var got atomic.Value
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got.Store(r.Header.Get("Authorization"))
	}))
	defer srv.Close()
	headerEnv(t, srv.URL)
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20local"))
	p, err := FromEnv("svc")
	if err != nil || !p.Enabled() {
		t.Fatalf("enabled=%v err=%v", p.Enabled(), err)
	}
	_, s := p.Start(context.Background(), "op", KindInternal)
	s.End()
	if err := p.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got.Load() != "Bearer local" {
		t.Fatalf("collector saw Authorization %q", got.Load())
	}
	if warn.Len() != 0 {
		t.Fatalf("loopback warned: %q", warn.String())
	}
}

// An endpoint that is not http(s), names no host, or carries user info
// leaves tracing off, without echoing the URL.
func TestAMalformedEndpointIsRefused(t *testing.T) {
	for _, raw := range []string{"ftp://collector:4318", "collector:4318", "https://user:sekrit@collector:4318", "https:///v1/traces"} {
		headerEnv(t, "")
		t.Setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", raw)
		p, err := FromEnv("svc")
		if err == nil || p.Enabled() {
			t.Fatalf("%s: enabled=%v err=%v", raw, p.Enabled(), err)
		}
		if !strings.Contains(err.Error(), "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT") || strings.Contains(err.Error(), "sekrit") {
			t.Fatalf("%s: err = %v", raw, err)
		}
	}
}

// A collector that redirects to another origin does not get the export
// replayed there with its headers: the redirect is refused.
func TestARedirectToAnotherOriginIsRefused(t *testing.T) {
	var elsewhere atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		elsewhere.Add(1)
	}))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/v1/traces", http.StatusTemporaryRedirect)
	}))
	defer srv.Close()
	headerEnv(t, srv.URL)
	t.Setenv("OTEL_EXPORTER_OTLP_HEADERS_FILE", ownerOnlyFile(t, "Authorization=Bearer%20sekrit-123"))
	p, err := FromEnv("svc")
	if err != nil {
		t.Fatal(err)
	}
	o := p.exp.(*OTLP)
	_, s := New("svc", nil).Start(context.Background(), "op", KindInternal)
	s.End()
	err = o.Export(context.Background(), []*Span{s})
	if err == nil || !strings.Contains(err.Error(), "refused a redirect") {
		t.Fatalf("err = %v, want the redirect refused", err)
	}
	if n := elsewhere.Load(); n != 0 {
		t.Fatalf("the other origin received %d requests", n)
	}
}
