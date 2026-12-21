package unity

import (
	"context"
	"crypto/x509"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// The workspace is a customer system and the client honours
// HTTPS_PROXY/NO_PROXY: calls go through a CONNECT tunnel, and TLS inside it
// is verified against the workspace's own name. Before, the transport had no
// Proxy and always connected directly.
func TestUnityCallsGoThroughTheProxyAndVerifyTheWorkspace(t *testing.T) {
	clearProxyEnv(t)
	var hits atomic.Int32
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		_, _ = w.Write([]byte(`{}`))
	}))
	t.Cleanup(srv.Close)
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	px := newConnectProxy(t, srv.Listener.Addr().String())
	t.Setenv("HTTPS_PROXY", px.URL())
	_, port, _ := net.SplitHostPort(srv.Listener.Addr().String())
	cols := []Column{{Name: "pan", Class: "pci", Mode: "tokenize", Contract: "c"}}
	client := func(host string) *Client {
		c := NewClient(Config{Host: host, Token: "dapi-test"})
		// The workspace's CA in place of the system roots; the transport,
		// and so its proxy, is the constructor's.
		c.http.Transport.(*http.Transport).TLSClientConfig.RootCAs = pool
		return c
	}

	// example.com is in httptest's certificate.
	if _, err := client("https://example.com:"+port).SetColumnTags(context.Background(), "cat.sch.t", cols, nil); err != nil {
		t.Fatalf("Unity through the proxy: %v", err)
	}
	if tg := px.Targets(); len(tg) == 0 || tg[0] != "example.com:"+port {
		t.Fatalf("proxy tunnels = %v, want a CONNECT to example.com:%s", tg, port)
	}
	seen := hits.Load()
	if _, err := client("https://wrong.example.net:"+port).SetColumnTags(context.Background(), "cat.sch.t", cols, nil); err == nil ||
		!strings.Contains(err.Error(), "certificate") {
		t.Fatalf("a workspace certificate for another name through the proxy: err = %v", err)
	}
	if hits.Load() != seen {
		t.Fatal("the misnamed attempt reached the workspace")
	}

	t.Setenv("NO_PROXY", ".invalid")
	before := len(px.Targets())
	_, _ = client("https://ws.invalid:"+port).SetColumnTags(context.Background(), "cat.sch.t", cols, nil)
	if _, err := client(srv.URL).SetColumnTags(context.Background(), "cat.sch.t", cols, nil); err != nil {
		t.Fatalf("loopback workspace: %v", err)
	}
	if tg := px.Targets(); len(tg) != before {
		t.Fatalf("NO_PROXY or loopback went through the proxy: %v", tg[before:])
	}

	t.Setenv("HTTPS_PROXY", "http://u:s3cret@proxy:notaport")
	_, err := NewClient(Config{Host: srv.URL, Token: "dapi-test"}).SetColumnTags(context.Background(), "cat.sch.t", cols, nil)
	if err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") || strings.Contains(err.Error(), "s3cret") {
		t.Fatalf("malformed HTTPS_PROXY: err = %v", err)
	}
}
