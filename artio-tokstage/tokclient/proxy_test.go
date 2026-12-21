package tokclient

import (
	"bufio"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"runtime"
	"strings"
	"sync"
	"testing"
)

// The proxy rule (proxy.go), tested the same way in every copy.

// clearProxyEnv unsets every variable the rule reads, for the test.
func clearProxyEnv(t *testing.T) {
	t.Helper()
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
		"NO_PROXY", "no_proxy", "KUBERNETES_SERVICE_HOST", proxyAnnouncedEnv} {
		t.Setenv(k, "")
	}
}

// connectProxy is an HTTP CONNECT proxy that records every tunnel it is asked
// for and splices each one to a fixed backend, so a test can name a
// destination that is not loopback (and so is proxied) while the bytes reach
// a local test server. It never sees inside the tunnel.
type connectProxy struct {
	ln      net.Listener
	backend string

	mu      sync.Mutex
	targets []string
	conns   map[net.Conn]struct{}
	closed  bool
	wg      sync.WaitGroup
}

func newConnectProxy(t *testing.T, backend string) *connectProxy {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := &connectProxy{ln: ln, backend: backend, conns: map[net.Conn]struct{}{}}
	p.wg.Add(1)
	go func() {
		defer p.wg.Done()
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			p.wg.Add(1)
			go func() { defer p.wg.Done(); p.handle(c) }()
		}
	}()
	t.Cleanup(func() {
		_ = ln.Close()
		p.mu.Lock()
		p.closed = true
		for c := range p.conns {
			_ = c.Close()
		}
		p.mu.Unlock()
		p.wg.Wait()
	})
	return p
}

func (p *connectProxy) URL() string { return "http://" + p.ln.Addr().String() }

func (p *connectProxy) Targets() []string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]string(nil), p.targets...)
}

func (p *connectProxy) track(c net.Conn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return false
	}
	p.conns[c] = struct{}{}
	return true
}

func (p *connectProxy) handle(c net.Conn) {
	defer c.Close()
	if !p.track(c) {
		return
	}
	br := bufio.NewReader(c)
	req, err := http.ReadRequest(br)
	if err != nil || req.Method != http.MethodConnect {
		return
	}
	p.mu.Lock()
	p.targets = append(p.targets, req.Host)
	p.mu.Unlock()
	up, err := net.Dial("tcp", p.backend)
	if err != nil {
		_, _ = io.WriteString(c, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
		return
	}
	defer up.Close()
	if !p.track(up) {
		return
	}
	if _, err := io.WriteString(c, "HTTP/1.1 200 Connection established\r\n\r\n"); err != nil {
		return
	}
	done := make(chan struct{}, 2)
	go func() { _, _ = io.Copy(up, br); done <- struct{}{} }()
	go func() { _, _ = io.Copy(c, up); done <- struct{}{} }()
	<-done
	_ = c.Close()
	_ = up.Close()
	<-done
}

func mustParseURL(t *testing.T, s string) *url.URL {
	t.Helper()
	u, err := url.Parse(s)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

func TestProxyHonoursEnvAndNoProxy(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv("HTTPS_PROXY", "http://proxy.corp.example:3128")
	t.Setenv("NO_PROXY", "internal.example, .svc ,10.0.0.0/8,192.0.2.7,api.example:8443")
	c, err := loadProxyConfig()
	if err != nil {
		t.Fatal(err)
	}
	for dest, proxied := range map[string]bool{
		"https://vault.example.net:8200":   true,
		"https://internal.example/v1":      false,
		"https://a.internal.example/v1":    false,
		"https://notinternal.example/v1":   true,
		"https://vault.ns.svc:8200":        false,
		"https://10.1.2.3:8200":            false,
		"https://192.0.2.7:8200":           false,
		"https://192.0.2.8:8200":           true,
		"https://api.example:8443/x":       false,
		"https://api.example/x":            true,
		"http://vault.example.net:8200/v1": false, // no HTTP_PROXY
	} {
		if got := c.proxyFor(mustParseURL(t, dest)); (got != nil) != proxied {
			t.Errorf("%s: proxied = %v, want %v", dest, got != nil, proxied)
		}
	}
	// The lower-case spelling, where it is a separate variable. On Windows
	// environment names are case-insensitive, so no_proxy and NO_PROXY are
	// one variable and clearing NO_PROXY would clear it again: the
	// upper-case spelling is exercised instead.
	noProxyName := "no_proxy"
	if runtime.GOOS == "windows" {
		noProxyName = "NO_PROXY"
	} else {
		t.Setenv("NO_PROXY", "")
	}
	t.Setenv(noProxyName, "*")
	if c, err = loadProxyConfig(); err != nil || c.proxyFor(mustParseURL(t, "https://vault.example.net")) != nil {
		t.Fatalf("%s=* still proxied (err %v)", noProxyName, err)
	}
}

func TestProxyAlwaysDirect(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv("HTTPS_PROXY", "http://proxy.corp.example:3128")
	t.Setenv("HTTP_PROXY", "http://proxy.corp.example:3128")
	t.Setenv("KUBERNETES_SERVICE_HOST", "10.96.0.1")
	c, err := loadProxyConfig()
	if err != nil {
		t.Fatal(err)
	}
	for _, d := range []string{
		"https://127.0.0.1:8200", "https://127.9.9.9:8200", "https://[::1]:8200", "https://localhost:8200",
		"https://LOCALHOST.:8200", "https://vault.localhost:8200",
		"http://169.254.169.254/latest/meta-data/", "http://[fe80::1]/", "http://[fd00:ec2::254]/",
		"http://metadata.google.internal/computeMetadata/v1/",
		"https://10.96.0.1:443/api", "https://kubernetes.default.svc/api",
		"https://kubernetes.default.svc.cluster.local/api", "https://kubernetes.default/api",
	} {
		if p := c.proxyFor(mustParseURL(t, d)); p != nil {
			t.Errorf("%s went to proxy %v; it must always be direct", d, p)
		}
	}
	if !ProxyAlwaysDirect("169.254.169.254") || ProxyAlwaysDirect("vault.example.net") {
		t.Fatal("ProxyAlwaysDirect disagrees with proxyFor")
	}
}

func TestProxyMalformedRefused(t *testing.T) {
	for _, tc := range []struct{ name, val string }{
		{"HTTPS_PROXY", "http://user:s3cret@proxy:notaport"},
		{"HTTPS_PROXY", "ftp://proxy:21"},
		{"HTTPS_PROXY", "http://proxy:3128/some/path"},
		{"HTTPS_PROXY", "http://:3128"},
		{"https_proxy", "http://proxy:99999"},
		{"HTTP_PROXY", "http://proxy:3128?x=1"},
		{"HTTPS_PROXY", "http://[::1"},
	} {
		t.Run(tc.name+"="+tc.val, func(t *testing.T) {
			clearProxyEnv(t)
			t.Setenv(tc.name, tc.val)
			for what, f := range map[string]func() error{
				"ProxyStartup":   func() error { _, err := ProxyStartup(); return err },
				"ProxyTransport": func() error { _, err := ProxyTransport(); return err },
			} {
				err := f()
				if err == nil {
					t.Fatalf("%s accepted it", what)
				}
				// On Windows environment names are case-insensitive: the
				// variable is found, and named, by its upper-case spelling.
				named := strings.Contains(err.Error(), tc.name) ||
					(runtime.GOOS == "windows" && strings.Contains(err.Error(), strings.ToUpper(tc.name)))
				if !named || strings.Contains(err.Error(), "s3cret") {
					t.Fatalf("%s: error must name %s and not echo the value: %v", what, tc.name, err)
				}
			}
		})
	}
}

// captureStderr runs f with os.Stderr going to a pipe and returns what it wrote.
func captureStderr(t *testing.T, f func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	old := os.Stderr
	os.Stderr = w
	out := make(chan string)
	go func() { b, _ := io.ReadAll(r); out <- string(b) }()
	defer func() { os.Stderr = old }()
	f()
	_ = w.Close()
	os.Stderr = old
	return <-out
}

func TestProxyStartupWarnsOnceRedacted(t *testing.T) {
	clearProxyEnv(t)
	t.Setenv("HTTPS_PROXY", "http://alice:s3cret@proxy.corp.example:3128")
	t.Setenv("NO_PROXY", ".svc")
	var rec *string
	out := captureStderr(t, func() {
		var err error
		if rec, err = ProxyStartup(); err != nil {
			t.Error(err)
		}
		if _, err := ProxyStartup(); err != nil {
			t.Error(err)
		}
		if _, err := ProxyTransport(); err != nil {
			t.Error(err)
		}
	})
	if rec == nil || *rec != "http://REDACTED@proxy.corp.example:3128" {
		t.Fatalf("recorded proxy = %v", rec)
	}
	if n := strings.Count(out, "goes through the proxy"); n != 1 {
		t.Fatalf("warning printed %d times, want once:\n%s", n, out)
	}
	for _, want := range []string{"WARNING", "REDACTED@proxy.corp.example:3128", "NO_PROXY=.svc", "chosen by the proxy"} {
		if !strings.Contains(out, want) {
			t.Errorf("warning lacks %q:\n%s", want, out)
		}
	}
	if strings.Contains(out, "s3cret") || strings.Contains(out, "alice") {
		t.Fatalf("warning carries proxy credentials:\n%s", out)
	}

	clearProxyEnv(t)
	if rec, err := ProxyStartup(); err != nil || rec != nil {
		t.Fatalf("no proxy: record = %v, %v; want nil", rec, err)
	}
}

func TestProxyTunnelVerifiesDestination(t *testing.T) {
	clearProxyEnv(t)
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "ok")
	}))
	t.Cleanup(srv.Close)
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	px := newConnectProxy(t, srv.Listener.Addr().String())
	t.Setenv("HTTPS_PROXY", px.URL())
	tr, err := ProxyTransport()
	if err != nil {
		t.Fatal(err)
	}
	tr.TLSClientConfig = &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}
	cl := &http.Client{Transport: tr}
	_, port, _ := net.SplitHostPort(srv.Listener.Addr().String())

	// example.com is in httptest's certificate: tunnelled and verified.
	resp, err := cl.Get("https://example.com:" + port + "/")
	if err != nil {
		t.Fatalf("through the proxy: %v", err)
	}
	_ = resp.Body.Close()
	if got := px.Targets(); len(got) != 1 || got[0] != "example.com:"+port {
		t.Fatalf("proxy saw %v, want one CONNECT to example.com:%s", got, port)
	}
	// Another name is refused inside the tunnel: verified against the
	// destination, not the proxy.
	_, err = cl.Get("https://wrong.example.net:" + port + "/")
	var hn x509.HostnameError
	if !errors.As(err, &hn) {
		t.Fatalf("a certificate for another name: want a host name error, got %v", err)
	}
	// Loopback is direct.
	resp, err = cl.Get(srv.URL)
	if err != nil {
		t.Fatal(err)
	}
	_ = resp.Body.Close()
	if got := px.Targets(); len(got) != 2 {
		t.Fatalf("loopback went through the proxy: %v", got)
	}
}
