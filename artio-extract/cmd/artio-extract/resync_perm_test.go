package main

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// manifest.Write creates a manifest 0600; the resync rewrite used 0640, so a
// manifest it had to create came out group-readable.
func TestRewriteManifestIsOwnerOnly(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permission bits")
	}
	path := filepath.Join(t.TempDir(), "m.json")
	if err := rewriteManifest(path, []byte(`{"output":{"path":"x.parquet","pending_sync":[]}}`), nil); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if perm := fi.Mode().Perm(); perm&0o077 != 0 {
		t.Fatalf("rewritten manifest mode %o; want owner-only", perm)
	}
}
