package tokclient

import (
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
)

// Outbound proxies. Every HTTPS client in Artio — its own links (a Vault,
// Custody, Keyring) and customer systems (Databricks Unity) alike — honours
// HTTPS_PROXY, HTTP_PROXY and NO_PROXY (or their lower-case forms). An https
// destination is reached through an HTTP CONNECT tunnel; TLS runs end to end
// inside it and the certificate is verified against the destination's name
// with the client's own roots, never the proxy's.
//
// Some destinations are always direct, whatever the variables say, because
// they are host-local by definition: a proxy cannot reach them, and a token
// must not be handed to one on their behalf. They are loopback (localhost,
// 127.0.0.0/8, ::1), link-local addresses (169.254.0.0/16, fe80::/10, where
// cloud instance metadata lives) with the metadata names
// metadata.google.internal and fd00:ec2::254, and the in-cluster Kubernetes
// API (KUBERNETES_SERVICE_HOST, kubernetes.default.svc).
//
// A proxy variable that is not a usable proxy URL is refused, naming the
// variable and not echoing the value (it may hold a password). A proxy in
// use is announced on stderr once per process, its credentials redacted;
// ProxyStartup returns the same redacted value for a run's record.
//
// The same file is in artio-secrets, artio-ship, artio-run, artio-extract,
// artio-tokstage (tokclient) and artio-load (unity), kept identical.

// ProxyAlwaysDirectHosts names, for messages and docs, what is never proxied.
const ProxyAlwaysDirectHosts = "loopback, link-local and cloud metadata (169.254.0.0/16, fe80::/10, " +
	"metadata.google.internal, fd00:ec2::254), the in-cluster Kubernetes API"

// proxyAnnouncedEnv marks, with this process's id, that the proxy has been
// announced, so two copies of this file linked into one binary announce it
// once between them. A child process has another id and announces its own.
const proxyAnnouncedEnv = "ARTIO_PROXY_ANNOUNCED_PID"

type proxyConfig struct {
	https, http *url.URL
	noProxyRaw  string
	noProxyAll  bool
	noProxy     []proxyMatcher
	k8sHost     string
}

// ProxyStartup reads the proxy variables, refuses a malformed one, announces
// a proxy in use (once per process), and returns the proxy as a run records
// it: scheme, host and port with any credentials replaced by REDACTED, or
// nil when there is none.
func ProxyStartup() (*string, error) {
	c, err := loadProxyConfig()
	if err != nil {
		return nil, err
	}
	announceProxy(c)
	if r := c.redacted(); r != "" {
		return &r, nil
	}
	return nil, nil
}

// ProxyFunc is the http.Transport.Proxy for the environment as it is now.
func ProxyFunc() (func(*http.Request) (*url.URL, error), error) {
	c, err := loadProxyConfig()
	if err != nil {
		return nil, err
	}
	announceProxy(c)
	return func(req *http.Request) (*url.URL, error) { return c.proxyFor(req.URL), nil }, nil
}

// ProxyTransport is http.DefaultTransport's settings with Proxy set to
// ProxyFunc. Callers add their TLS configuration.
func ProxyTransport() (*http.Transport, error) {
	p, err := ProxyFunc()
	if err != nil {
		return nil, err
	}
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.Proxy = p
	return tr, nil
}

// ProxyAlwaysDirect reports whether host is one that is never proxied.
func ProxyAlwaysDirect(host string) bool {
	c := &proxyConfig{k8sHost: proxyNormHost(strings.TrimSpace(os.Getenv("KUBERNETES_SERVICE_HOST")))}
	return c.alwaysDirect(proxyNormHost(host))
}

func loadProxyConfig() (*proxyConfig, error) {
	c := &proxyConfig{}
	var err error
	if c.https, err = proxyVar("HTTPS_PROXY"); err != nil {
		return nil, err
	}
	if c.http, err = proxyVar("HTTP_PROXY"); err != nil {
		return nil, err
	}
	name, raw := proxyGetenv("NO_PROXY")
	c.noProxyRaw = raw
	if err := c.parseNoProxy(name, raw); err != nil {
		return nil, err
	}
	c.k8sHost = proxyNormHost(strings.TrimSpace(os.Getenv("KUBERNETES_SERVICE_HOST")))
	return c, nil
}

func (c *proxyConfig) redacted() string {
	switch {
	case c.https == nil && c.http == nil:
		return ""
	case c.http == nil:
		return proxyRedact(c.https)
	case c.https == nil:
		return proxyRedact(c.http)
	}
	hs, h := proxyRedact(c.https), proxyRedact(c.http)
	if hs == h {
		return hs
	}
	return "https:" + hs + " http:" + h
}

func proxyRedact(u *url.URL) string {
	s := u.Scheme + "://"
	if u.User != nil {
		s += "REDACTED@"
	}
	return s + u.Host
}

func (c *proxyConfig) proxyFor(u *url.URL) *url.URL {
	if u == nil {
		return nil
	}
	var p *url.URL
	switch u.Scheme {
	case "https", "wss":
		p = c.https
	case "http", "ws":
		p = c.http
	}
	if p == nil {
		return nil
	}
	host := proxyNormHost(u.Hostname())
	if c.alwaysDirect(host) || c.bypassed(host, proxyPortOf(u)) {
		return nil
	}
	return p
}

var proxyMetadataIPv6 = net.ParseIP("fd00:ec2::254")

func (c *proxyConfig) alwaysDirect(host string) bool {
	switch host {
	case "localhost", "metadata.google.internal",
		"kubernetes.default", "kubernetes.default.svc", "kubernetes.default.svc.cluster.local":
		return true
	}
	if strings.HasSuffix(host, ".localhost") {
		return true
	}
	if c.k8sHost != "" && host == c.k8sHost {
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		return ip.IsLoopback() || ip.IsLinkLocalUnicast() || ip.Equal(proxyMetadataIPv6)
	}
	return false
}

func (c *proxyConfig) bypassed(host, port string) bool {
	if c.noProxyAll {
		return true
	}
	ip := net.ParseIP(host)
	for _, m := range c.noProxy {
		if m.match(host, port, ip) {
			return true
		}
	}
	return false
}

// proxyMatcher is one NO_PROXY entry, read as Go's
// golang.org/x/net/http/httpproxy reads it: an IP or CIDR matches addresses;
// a name matches itself and its subdomains, a leading "." (or "*.") only
// subdomains; an optional :port restricts a name to that port.
type proxyMatcher struct {
	ipnet     *net.IPNet
	ip        net.IP
	suffix    string
	matchHost bool
	port      string
}

func (m proxyMatcher) match(host, port string, ip net.IP) bool {
	switch {
	case m.ipnet != nil:
		return ip != nil && m.ipnet.Contains(ip)
	case m.ip != nil:
		return ip != nil && m.ip.Equal(ip)
	}
	if m.port != "" && m.port != port {
		return false
	}
	return strings.HasSuffix(host, m.suffix) || (m.matchHost && host == m.suffix[1:])
}

func (c *proxyConfig) parseNoProxy(name, raw string) error {
	for _, p := range strings.Split(raw, ",") {
		p = strings.ToLower(strings.TrimSpace(p))
		if p == "" {
			continue
		}
		if p == "*" {
			c.noProxyAll = true
			continue
		}
		if _, n, err := net.ParseCIDR(p); err == nil {
			c.noProxy = append(c.noProxy, proxyMatcher{ipnet: n})
			continue
		}
		if ip := net.ParseIP(strings.Trim(p, "[]")); ip != nil {
			c.noProxy = append(c.noProxy, proxyMatcher{ip: ip})
			continue
		}
		host, port := p, ""
		if h, pt, err := net.SplitHostPort(p); err == nil {
			if ip := net.ParseIP(h); ip != nil {
				c.noProxy = append(c.noProxy, proxyMatcher{ip: ip})
				continue
			}
			host, port = h, pt
		}
		host = strings.TrimPrefix(proxyNormHost(host), "*")
		if host == "" || host == "." {
			return fmt.Errorf("%s has an empty entry where a host was expected", name)
		}
		m := proxyMatcher{port: port}
		if host[0] != '.' {
			m.matchHost = true
			host = "." + host
		}
		m.suffix = host
		c.noProxy = append(c.noProxy, m)
	}
	return nil
}

func proxyVar(upper string) (*url.URL, error) {
	name, raw := proxyGetenv(upper)
	if raw == "" {
		return nil, nil
	}
	u, reason := parseProxyURL(raw)
	if reason != "" {
		return nil, fmt.Errorf("%s is not a usable proxy URL (%s); set it to http://host:port "+
			"(with credentials, http://user:password@host:port) or unset it", name, reason)
	}
	return u, nil
}

func parseProxyURL(raw string) (*url.URL, string) {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme == "" || u.Host == "" {
		if strings.Contains(raw, "://") {
			return nil, "it does not parse as a URL"
		}
		// A bare host:port is http://host:port, as Go and curl read it.
		if u, err = url.Parse("http://" + raw); err != nil {
			return nil, "it does not parse as a URL"
		}
	}
	switch u.Scheme {
	case "http", "https", "socks5", "socks5h":
	default:
		return nil, "scheme " + strconv.Quote(u.Scheme) + " is not http, https or socks5"
	}
	if u.Hostname() == "" {
		return nil, "it names no host"
	}
	if p := u.Port(); p != "" {
		n, err := strconv.Atoi(p)
		if err != nil || n < 1 || n > 65535 {
			return nil, "the port is not a number from 1 to 65535"
		}
	}
	if u.Path != "" && u.Path != "/" {
		return nil, "a proxy URL has no path"
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return nil, "a proxy URL has no query or fragment"
	}
	return u, ""
}

func proxyGetenv(upper string) (name, value string) {
	if v := strings.TrimSpace(os.Getenv(upper)); v != "" {
		return upper, v
	}
	lower := strings.ToLower(upper)
	return lower, strings.TrimSpace(os.Getenv(lower))
}

func proxyNormHost(h string) string {
	return strings.TrimSuffix(strings.ToLower(h), ".")
}

func proxyPortOf(u *url.URL) string {
	if p := u.Port(); p != "" {
		return p
	}
	switch u.Scheme {
	case "https", "wss":
		return "443"
	case "http", "ws":
		return "80"
	}
	return ""
}

var proxyAnnounceMu sync.Mutex

func announceProxy(c *proxyConfig) {
	if c.https == nil && c.http == nil {
		return
	}
	proxyAnnounceMu.Lock()
	defer proxyAnnounceMu.Unlock()
	pid := strconv.Itoa(os.Getpid())
	if os.Getenv(proxyAnnouncedEnv) == pid {
		return
	}
	_ = os.Setenv(proxyAnnouncedEnv, pid)
	noProxy := c.noProxyRaw
	if noProxy == "" {
		noProxy = "(unset)"
	}
	fmt.Fprintf(os.Stderr, "WARNING: outbound HTTP(S) goes through the proxy %s (NO_PROXY=%s): the address actually "+
		"connected to is chosen by the proxy, not by Artio. TLS is end to end and verified against each destination, "+
		"never the proxy. Always direct: %s.\n", c.redacted(), noProxy, ProxyAlwaysDirectHosts)
}
