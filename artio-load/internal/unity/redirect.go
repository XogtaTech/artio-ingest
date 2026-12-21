package unity

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strings"
)

// sameOrigin is the client's CheckRedirect. A token request carries the
// service principal's client_secret in its body and a tag call carries the
// bearer in a header; Go replays a 307/308 body, and custom headers, to
// wherever a redirect points. So a redirect is followed only when it keeps
// the workspace's scheme, host and port, and anything else is refused,
// naming both ends and nothing of the request.
func sameOrigin(req *http.Request, via []*http.Request) error {
	if len(via) >= 10 {
		return errors.New("unity: stopped after 10 redirects")
	}
	if len(via) == 0 {
		return nil
	}
	from := via[0].URL
	if !strings.EqualFold(req.URL.Scheme, from.Scheme) || originHostPort(req.URL) != originHostPort(from) {
		return fmt.Errorf("unity: refused a redirect from %s://%s to %s://%s: the workspace is followed only to the same scheme, host and port",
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
