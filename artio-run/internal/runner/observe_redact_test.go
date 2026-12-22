package runner

import (
	"bytes"
	"log/slog"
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
