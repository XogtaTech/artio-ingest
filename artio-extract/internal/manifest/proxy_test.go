package manifest

import (
	"encoding/json"
	"strings"
	"testing"
)

// Every manifest records the outbound proxy the process used (set by main at
// startup, redacted), or null when it connected directly.
func TestManifestRecordsTheProxy(t *testing.T) {
	old := Proxy
	t.Cleanup(func() { Proxy = old })

	Proxy = nil
	b, err := json.Marshal(New("sql", "t"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"proxy":null`) {
		t.Fatalf("direct: %s", b)
	}
	p := "http://REDACTED@proxy.corp.example:3128"
	Proxy = &p
	if b, _ = json.Marshal(New("sql", "t")); !strings.Contains(string(b), `"proxy":"http://REDACTED@proxy.corp.example:3128"`) {
		t.Fatalf("proxied: %s", b)
	}
}
