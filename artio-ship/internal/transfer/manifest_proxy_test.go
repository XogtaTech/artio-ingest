package transfer_test

import (
	"encoding/json"
	"os"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/transfer"
)

// The manifest records the outbound proxy the transfer used, credentials
// redacted, or null when it connected directly.
func TestManifestWriter_RecordsTheProxy(t *testing.T) {
	for _, k := range []string{"HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy",
		"NO_PROXY", "no_proxy", "ARTIO_PROXY_ANNOUNCED_PID"} {
		t.Setenv(k, "")
	}
	read := func() (map[string]any, string) {
		t.Helper()
		result, err := transfer.NewWriter(newManifestConfig(t), newTestLogger(t)).
			Write(transfer.StatusSuccess, successCopyResult(), transfer.RemoteSummary(), 1)
		if err != nil {
			t.Fatalf("Write: %v", err)
		}
		data, _ := os.ReadFile(result.Path)
		var parsed map[string]any
		if err := json.Unmarshal(data, &parsed); err != nil {
			t.Fatal(err)
		}
		return parsed, string(data)
	}
	m, _ := read()
	if v, ok := m["proxy"]; !ok || v != nil {
		t.Fatalf("direct transfer: proxy = %v (present %v), want null", v, ok)
	}
	t.Setenv("HTTPS_PROXY", "http://alice:s3cret@proxy.corp.example:3128")
	m, raw := read()
	if m["proxy"] != "http://REDACTED@proxy.corp.example:3128" {
		t.Fatalf("proxy = %v", m["proxy"])
	}
	if strings.Contains(raw, "s3cret") || strings.Contains(raw, "alice") {
		t.Fatalf("manifest carries the proxy credentials:\n%s", raw)
	}
}
