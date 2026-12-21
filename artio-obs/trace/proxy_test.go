package trace

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

func clearProxyEnv(t *testing.T) {
	for _, v := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy",
		"OTEL_SDK_DISABLED", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "OTEL_EXPORTER_OTLP_ENDPOINT"} {
		t.Setenv(v, "")
	}
}

// The OTLP exporter FromEnv builds, and Transport over a nil base, go
// through HTTP_PROXY to a collector that is not host-local, and direct to
// one on loopback.
func TestExportersHonourTheProxy(t *testing.T) {
	clearProxyEnv(t)
	var mu sync.Mutex
	var seen []string
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Method+" "+r.URL.String())
		mu.Unlock()
	}))
	defer proxy.Close()
	t.Setenv("HTTP_PROXY", proxy.URL)
	t.Setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "http://collector.test:4318/v1/traces")
	p, err := FromEnv("svc")
	if err != nil {
		t.Fatal(err)
	}
	_, s := p.Start(context.Background(), "op", KindServer)
	s.End()
	if err := p.Shutdown(context.Background()); err != nil {
		t.Fatal(err)
	}
	resp, err := (&http.Client{Transport: Transport(New("svc", nil), nil)}).Get("http://api.test/x")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	mu.Lock()
	got := strings.Join(seen, "|")
	mu.Unlock()
	if got != "POST http://collector.test:4318/v1/traces|GET http://api.test/x" {
		t.Fatalf("the proxy saw %q", got)
	}

	var direct int
	coll := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { direct++ }))
	defer coll.Close()
	t.Setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", coll.URL+"/v1/traces")
	p, err = FromEnv("svc")
	if err != nil {
		t.Fatal(err)
	}
	_, s = p.Start(context.Background(), "op", KindServer)
	s.End()
	if err := p.Shutdown(context.Background()); err != nil || direct != 1 {
		t.Fatalf("loopback collector: %v, %d direct", err, direct)
	}
}

// A malformed proxy variable leaves tracing off and is the error, naming the
// variable and not its value; Transport over a nil base fails its requests
// with the same error rather than sending them.
func TestAMalformedProxyIsRefused(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv("HTTPS_PROXY", "ftp://user:s3cret@proxy.test:21")
	t.Setenv("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "https://collector.test/v1/traces")
	if _, err := FromEnv("svc"); err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("FromEnv: %v", err)
	}
	_, err := (&http.Client{Transport: Transport(New("svc", nil), nil)}).Get("https://api.test/x")
	if err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("Transport: %v", err)
	}
}
