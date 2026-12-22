package governance

import (
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

// A collector URL can carry user info, a per-tenant path or an api_key
// query; a lineage error names its origin and nothing else.

// leaked are the parts of the collector URLs below that must never appear
// in an error.
var leaked = []string{"lineage-user", "s3cret", "tenant-7", "api_key", "tok-123", "/api/v1/lineage"}

func assertOriginOnly(t *testing.T, msg, origin string) {
	t.Helper()
	if !strings.Contains(msg, origin) {
		t.Errorf("error does not name the origin %s: %q", origin, msg)
	}
	for _, part := range leaked {
		if strings.Contains(msg, part) {
			t.Errorf("error echoes %q of the collector URL: %q", part, msg)
		}
	}
}

func TestEmitErrorNamesTheOriginOnly(t *testing.T) {
	raw := "https://lineage-user:s3cret@collector.example:8443/tenant-7/?api_key=tok-123"
	e := &EmitError{URL: raw, Sent: 1, Total: 3, Err: &url.Error{
		Op: "Post", URL: raw + "/api/v1/lineage", Err: errors.New("connection refused"),
	}}
	msg := e.Error()
	assertOriginOnly(t, msg, "https://collector.example:8443")
	if !strings.Contains(msg, "connection refused") || !strings.Contains(msg, "sent 1 of 3") {
		t.Errorf("error lost what went wrong: %q", msg)
	}
}

func TestEmitErrorDoesNotEchoAnUnparseableURL(t *testing.T) {
	raw := "https://lineage-user:s3cret@collector.example:port/tenant-7?api_key=tok-123"
	msg := (&EmitError{URL: raw, Total: 1, Err: errors.New("x")}).Error()
	assertOriginOnly(t, msg, "the configured endpoint")
}

// The collector answers 500: the error names the status and the origin.
func TestEmitRejectedNamesTheOriginOnly(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()
	host := strings.TrimPrefix(srv.URL, "http://")
	err := Emit(srv.Client(), "http://"+host+"/tenant-7/?api_key=tok-123", []OpenLineageRunEvent{{}})
	if err == nil {
		t.Fatal("a 500 from the collector was not reported")
	}
	assertOriginOnly(t, err.Error(), "http://"+host)
}

// The collector cannot be reached: http.Client.Do's *url.Error repeats the
// request URL whole, user info included; the error must not.
func TestEmitUnreachableNamesTheOriginOnly(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	host := ln.Addr().String()
	_ = ln.Close()
	collector := "http://lineage-user:s3cret@" + host + "/tenant-7/?api_key=tok-123"
	err = Emit(&http.Client{}, collector, []OpenLineageRunEvent{{}})
	if err == nil {
		t.Fatal("an unreachable collector was not reported")
	}
	assertOriginOnly(t, err.Error(), "http://"+host)
}
