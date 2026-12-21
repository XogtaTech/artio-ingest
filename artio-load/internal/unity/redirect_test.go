package unity

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// A workspace whose token endpoint answers 307/308 to another host does not
// get the client_secret replayed there: the redirect is refused and the
// other host sees nothing.
func TestTheClientSecretIsNotReplayedToAnotherHost(t *testing.T) {
	for _, code := range []int{http.StatusTemporaryRedirect, http.StatusPermanentRedirect} {
		var elsewhere atomic.Int32
		var leaked atomic.Bool
		other := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			elsewhere.Add(1)
			_ = r.ParseForm()
			if r.PostForm.Get("client_secret") != "" {
				leaked.Store(true)
			}
		}))
		ws := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, other.URL+tokenPath, code)
		}))
		c := NewClient(Config{Host: ws.URL, ClientID: "sp-1234", ClientSecret: "very-secret"})
		// Trust the test servers' certificate; keep the client's own redirect
		// policy.
		c.http.Transport = ws.Client().Transport
		err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci")
		if err == nil || !strings.Contains(err.Error(), "refused a redirect") {
			t.Fatalf("%d: err = %v, want the redirect refused", code, err)
		}
		if strings.Contains(err.Error(), "very-secret") {
			t.Fatalf("%d: the error carries the secret: %v", code, err)
		}
		if elsewhere.Load() != 0 || leaked.Load() {
			t.Fatalf("%d: the other host received %d requests (secret leaked: %v)", code, elsewhere.Load(), leaked.Load())
		}
		ws.Close()
		other.Close()
	}
}

// A redirect within the workspace is followed.
func TestASameOriginRedirectIsFollowed(t *testing.T) {
	var tagged atomic.Int32
	var ws *httptest.Server
	ws = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.URL.Path, "/moved") {
			http.Redirect(w, r, ws.URL+"/moved", http.StatusTemporaryRedirect)
			return
		}
		tagged.Add(1)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer ws.Close()
	c := NewClient(Config{Host: ws.URL, Token: "tok"})
	c.http.Transport = ws.Client().Transport
	if err := c.SetTag(context.Background(), "main.raw.t.c", ClassKey, "pci"); err != nil {
		t.Fatal(err)
	}
	if tagged.Load() != 1 {
		t.Fatalf("tagged %d times", tagged.Load())
	}
}
