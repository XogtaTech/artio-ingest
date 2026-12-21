package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
)

// The ingest manifest records the outbound proxy the load used (redacted, as
// main read it at startup), or null when it connected directly.
func TestIngestManifestRecordsTheProxy(t *testing.T) {
	old := runProxy
	t.Cleanup(func() { runProxy = old })
	in := filepath.Join(t.TempDir(), "in.json")
	if err := os.WriteFile(in, []byte(`{}`), 0o600); err != nil {
		t.Fatal(err)
	}
	c := &commonFlags{inputManifest: in}

	runProxy = nil
	im, err := newIngestManifest("append", c, &inmanifest.Manifest{})
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := json.Marshal(im); !strings.Contains(string(b), `"proxy":null`) {
		t.Fatalf("direct: %s", b)
	}
	p := "http://REDACTED@proxy.corp.example:3128"
	runProxy = &p
	if im, err = newIngestManifest("append", c, &inmanifest.Manifest{}); err != nil {
		t.Fatal(err)
	}
	if b, _ := json.Marshal(im); !strings.Contains(string(b), `"proxy":"http://REDACTED@proxy.corp.example:3128"`) {
		t.Fatalf("proxied: %s", b)
	}
}
