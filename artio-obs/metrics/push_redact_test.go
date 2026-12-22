package metrics

import (
	"context"
	"net"
	"strings"
	"testing"
)

// A gateway that cannot be reached: http.Client.Do's *url.Error repeats the
// request URL whole. The error names the gateway's origin, never its path
// or query (which can carry a tenant or a token) or the pushed job's path.
func TestPushErrorNamesTheOriginOnly(t *testing.T) {
	clearProxyEnv(t)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	host := ln.Addr().String()
	_ = ln.Close()
	err = NewRegistry().Push(context.Background(), "http://"+host+"/tenant-7?token=tok-123", "job1", map[string]string{"pipeline": "p1"})
	if err == nil {
		t.Fatal("an unreachable gateway was not reported")
	}
	msg := err.Error()
	if !strings.Contains(msg, "http://"+host) {
		t.Errorf("error does not name the origin: %q", msg)
	}
	for _, part := range []string{"tenant-7", "token", "tok-123", "/metrics/job", "pipeline"} {
		if strings.Contains(msg, part) {
			t.Errorf("error echoes %q of the gateway URL: %q", part, msg)
		}
	}
}
