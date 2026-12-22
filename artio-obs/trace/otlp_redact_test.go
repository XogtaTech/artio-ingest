package trace

import (
	"context"
	"net"
	"strings"
	"testing"
)

// A collector that cannot be reached: http.Client.Do's *url.Error repeats
// the request URL whole. The error names the collector's origin, never its
// path or query (an api_key parameter is a credential).
func TestExportErrorNamesTheOriginOnly(t *testing.T) {
	clearProxyEnv(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	host := ln.Addr().String()
	_ = ln.Close()
	o := &OTLP{URL: "http://" + host + "/tenant-7/v1/traces?api_key=tok-123"}
	_, s := New("svc", nil).Start(context.Background(), "op", KindInternal)
	s.End()
	err = o.Export(context.Background(), []*Span{s})
	if err == nil {
		t.Fatal("an unreachable collector was not reported")
	}
	msg := err.Error()
	if !strings.Contains(msg, "http://"+host) {
		t.Errorf("error does not name the origin: %q", msg)
	}
	for _, part := range []string{"tenant-7", "/v1/traces", "api_key", "tok-123"} {
		if strings.Contains(msg, part) {
			t.Errorf("error echoes %q of the collector URL: %q", part, msg)
		}
	}
}
