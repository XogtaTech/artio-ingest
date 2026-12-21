package metrics

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// recordingProxy answers every request itself and records its request line.
func recordingProxy(t *testing.T) (*httptest.Server, func() []string) {
	t.Helper()
	var mu sync.Mutex
	var seen []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seen = append(seen, r.Method+" "+r.URL.String())
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	t.Cleanup(srv.Close)
	return srv, func() []string { mu.Lock(); defer mu.Unlock(); return append([]string(nil), seen...) }
}

func clearProxyEnv(t *testing.T) {
	for _, v := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(v, "")
	}
}

// A Pushgateway reached through HTTP_PROXY goes through it; NO_PROXY and the
// host-local destinations do not.
func TestPushHonoursTheProxy(t *testing.T) {
	clearProxyEnv(t)
	proxy, seen := recordingProxy(t)
	t.Setenv("HTTP_PROXY", proxy.URL)
	r := NewRegistry()
	r.NewCounter("artio_test_total", "test").With().Inc()
	if err := r.Push(context.Background(), "http://pushgw.test:9091", "job1", nil); err != nil {
		t.Fatal(err)
	}
	if s := seen(); len(s) != 1 || s[0] != "PUT http://pushgw.test:9091/metrics/job/job1" {
		t.Fatalf("the proxy saw %q", s)
	}

	// Loopback is direct: the gateway itself answers, not the proxy.
	var direct int
	gw := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { direct++ }))
	defer gw.Close()
	if err := r.Push(context.Background(), gw.URL, "job1", nil); err != nil || direct != 1 {
		t.Fatalf("loopback push: %v, %d direct", err, direct)
	}
	// Cloud metadata is never proxied: the attempt goes direct (and times
	// out here), the proxy never sees it.
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	_ = r.Push(ctx, "http://169.254.169.254:9", "job1", nil)
	t.Setenv("NO_PROXY", "pushgw.test")
	ctx2, cancel2 := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel2()
	_ = r.Push(ctx2, "http://pushgw.test:9091", "job1", nil)
	if s := seen(); len(s) != 1 {
		t.Fatalf("a metadata or NO_PROXY push reached the proxy: %q", s)
	}
}

// A malformed proxy variable is refused, naming the variable, not its value.
func TestPushRefusesAMalformedProxy(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv("HTTP_PROXY", "http://user:s3cret@proxy.test:notaport")
	err := NewRegistry().Push(context.Background(), "http://pushgw.test:9091", "job1", nil)
	if err == nil || !strings.Contains(err.Error(), "HTTP_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("a malformed proxy: %v", err)
	}
}
