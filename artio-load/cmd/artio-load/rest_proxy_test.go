package main

import (
	"bufio"
	"context"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	icerest "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/rest"
)

// connectRecorder is a proxy that records the request line of each request it
// is asked to carry and refuses it, so nothing is ever reached through it.
type connectRecorder struct {
	ln   net.Listener
	mu   sync.Mutex
	seen []string
}

func newConnectRecorder(t *testing.T) *connectRecorder {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := &connectRecorder{ln: ln}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				_ = c.SetDeadline(time.Now().Add(5 * time.Second))
				line, err := bufio.NewReader(c).ReadString('\n')
				if err != nil {
					return
				}
				r.mu.Lock()
				r.seen = append(r.seen, strings.TrimSpace(line))
				r.mu.Unlock()
				_, _ = c.Write([]byte("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"))
			}(c)
		}
	}()
	return r
}

func (r *connectRecorder) asked(host string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, l := range r.seen {
		if strings.HasPrefix(l, "CONNECT "+host+":") {
			return true
		}
	}
	return false
}

func openRESTCatalog(uri string) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, _ = icerest.NewCatalog(ctx, "proxy-test", uri)
}

// startProxy hands artio-load's proxy rule to the iceberg-go fork's REST
// catalog, whose own transports would otherwise use http.ProxyFromEnvironment:
// the in-cluster Kubernetes API is always direct under the rule (Go's default
// proxies it), and any other host still goes through the proxy.
func TestStartProxyGivesTheRESTCatalogTheProxyRule(t *testing.T) {
	rec := newConnectRecorder(t)
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy",
		"KUBERNETES_SERVICE_HOST"} {
		t.Setenv(k, "")
	}
	t.Setenv("HTTPS_PROXY", "http://"+rec.ln.Addr().String())
	t.Cleanup(func() { icerest.SetProxy(nil) })

	// Control: the catalog's requests go through whatever SetProxy was given.
	icerest.SetProxy(func(*http.Request) (*url.URL, error) {
		return &url.URL{Scheme: "http", Host: rec.ln.Addr().String()}, nil
	})
	openRESTCatalog("https://kubernetes.default.svc:8443")
	if !rec.asked("kubernetes.default.svc") {
		t.Fatal("control: the REST catalog did not use the proxy function SetProxy was given")
	}

	rec.mu.Lock()
	rec.seen = nil
	rec.mu.Unlock()
	if _, err := startProxy(); err != nil {
		t.Fatal(err)
	}
	openRESTCatalog("https://kubernetes.default.svc:8443")
	if rec.asked("kubernetes.default.svc") {
		t.Fatal("after startProxy the REST catalog sent the in-cluster Kubernetes API to the proxy; the rule keeps it direct")
	}
	openRESTCatalog("https://catalog.example.test")
	if !rec.asked("catalog.example.test") {
		t.Fatal("after startProxy the REST catalog did not send an ordinary host through HTTPS_PROXY")
	}
}

// A malformed proxy variable stops startProxy before anything is installed.
func TestStartProxyRefusesAMalformedVariable(t *testing.T) {
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}
	t.Setenv("HTTPS_PROXY", "http://proxy.example:3128")
	t.Setenv("https_proxy", "http://other.example:3128")
	if _, err := startProxy(); err == nil || !strings.Contains(err.Error(), "HTTPS_PROXY") {
		t.Fatalf("both spellings differing: err = %v, want a refusal naming HTTPS_PROXY", err)
	}
}
