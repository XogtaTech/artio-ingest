package runner

import (
	"bytes"
	"log/slog"
	"net"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
)

// The "pushing run metrics" warning names the Pushgateway by its origin:
// the address's user info, path and query can carry a credential.
func TestMetricsPushWarningNamesTheOriginOnly(t *testing.T) {
	var buf bytes.Buffer
	log := slog.New(slog.NewTextHandler(&buf, nil))
	gateway := "http://gw-user:s3cret@127.0.0.1:1/tenant-7?token=tok-123"
	publish(log, metrics.NewRegistry(), t.TempDir(), gateway, "p1")
	out := buf.String()
	if !strings.Contains(out, "pushing run metrics") || !strings.Contains(out, "gateway=http://127.0.0.1:1 ") {
		t.Fatalf("no warning naming the origin: %q", out)
	}
	for _, part := range []string{"gw-user", "s3cret", "tenant-7", "token", "tok-123"} {
		if strings.Contains(out, part) {
			t.Errorf("warning echoes %q of the gateway address: %q", part, out)
		}
	}
}

// An unreachable gateway: the error artio-obs returns (v1.3.1 and later)
// carries the origin, not the request URL with its path and query, so the
// warning shows neither in either attribute.
func TestMetricsPushWarningErrorNamesTheOriginOnly(t *testing.T) {
	t.Setenv("HTTP_PROXY", "")
	t.Setenv("HTTPS_PROXY", "")
	t.Setenv("http_proxy", "")
	t.Setenv("https_proxy", "")
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	host := ln.Addr().String()
	_ = ln.Close()
	var buf bytes.Buffer
	log := slog.New(slog.NewTextHandler(&buf, nil))
	publish(log, metrics.NewRegistry(), t.TempDir(), "http://"+host+"/tenant-7?token=tok-123", "p1")
	out := buf.String()
	if !strings.Contains(out, "gateway=http://"+host+" ") || !strings.Contains(out, "error=") {
		t.Fatalf("no warning naming the origin and the failure: %q", out)
	}
	for _, part := range []string{"tenant-7", "token", "tok-123", "/metrics/job", "pipeline"} {
		if strings.Contains(out, part) {
			t.Errorf("warning echoes %q of the gateway address: %q", part, out)
		}
	}
}
