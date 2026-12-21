package metrics

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

// A gateway address that is not http(s) or carries user info is refused
// before anything is sent, without echoing it.
func TestPushRefusesAMalformedGateway(t *testing.T) {
	clearProxyEnv(t)
	for _, raw := range []string{"ftp://gw:9091", "https://user:sekrit@gw:9091", "gw:9091"} {
		err := NewRegistry().Push(context.Background(), raw, "job1", nil)
		if err == nil || strings.Contains(err.Error(), "sekrit") {
			t.Fatalf("%s: err = %v", raw, err)
		}
	}
}

// A gateway that redirects to another origin does not get the push replayed
// there.
func TestPushRefusesACrossOriginRedirect(t *testing.T) {
	clearProxyEnv(t)
	var elsewhere atomic.Int32
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { elsewhere.Add(1) }))
	defer other.Close()
	gw := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, other.URL+"/metrics/job/job1", http.StatusPermanentRedirect)
	}))
	defer gw.Close()
	err := NewRegistry().Push(context.Background(), gw.URL, "job1", nil)
	if err == nil || !strings.Contains(err.Error(), "refused a redirect") {
		t.Fatalf("err = %v", err)
	}
	if elsewhere.Load() != 0 {
		t.Fatal("the push was replayed to another origin")
	}
}
