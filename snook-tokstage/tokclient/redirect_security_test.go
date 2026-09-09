package tokclient

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func TestRedirectNeverReceivesPANBatch(t *testing.T) {
	for _, status := range []int{301, 302, 303, 307, 308} {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			var reached atomic.Int64
			sink := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				reached.Add(1)
				fmt.Fprint(w, `{"tokens":["synthetic-token"]}`)
			}))
			defer sink.Close()
			vault := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				http.Redirect(w, r, sink.URL, status)
			}))
			defer vault.Close()
			for _, supplied := range []*http.Client{nil, vault.Client()} {
				c, err := New(Options{Endpoint: vault.URL, Auth: "synthetic-secret", HTTPClient: supplied})
				if err != nil {
					t.Fatal(err)
				}
				if supplied != nil && supplied.CheckRedirect != nil {
					t.Fatal("constructor mutated shared client")
				}
				_, _, err = c.post(context.Background(), []byte(`{"pans":["4111111111111111"]}`))
				if err == nil || reached.Load() != 0 {
					t.Fatal("redirect was followed or accepted")
				}
			}
		})
	}
}
func TestVaultErrorBodyDoesNotBecomeManifestContent(t *testing.T) {
	for _, status := range []int{400, 401, 500, 503} {
		t.Run(fmt.Sprint(status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(status)
				fmt.Fprint(w, `{"error":"PAN 4111111111111111 credential synthetic-secret"}`)
			}))
			defer server.Close()
			c, err := New(Options{Endpoint: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			_, _, err = c.post(context.Background(), []byte(`{}`))
			if err == nil || strings.Contains(err.Error(), "4111111111111111") || strings.Contains(err.Error(), "synthetic-secret") {
				t.Fatal("vault error echoed a PAN or credential into diagnostics")
			}
		})
	}
}

