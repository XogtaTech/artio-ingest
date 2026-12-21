package reverse

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/localfs"
)

// Pentest 2026-12-21, B-01: the local-directory default was a check of the
// path's spelling, so a base that is (or is a symlink to) a network or FUSE
// mount received clear values with no egress "permitted". It is protected
// now, and validate says why.
func TestALocalBaseOnANetworkFilesystemIsProtected(t *testing.T) {
	c, err := load(t, baseContract)
	if err != nil {
		t.Fatal(err)
	}
	real := fsOfPath
	t.Cleanup(func() { fsOfPath = real })
	share := t.TempDir()
	base := filepath.Join(t.TempDir(), "settlement")
	if err := os.Symlink(share, base); err != nil {
		t.Fatal(err)
	}
	var asked string
	fsOfPath = func(p string) (localfs.FS, error) {
		asked = p
		return localfs.FS{Name: "smb2", Network: true}, nil
	}
	dec, err := c.Egress(map[string]Connection{"settlement": {Driver: "file", BasePath: base}}, "")
	if err != nil {
		t.Fatal(err)
	}
	if dec.Policy != "protected" || !strings.Contains(dec.Source, "smb2") || asked != base {
		t.Fatalf("policy %s (%s), asked %q", dec.Policy, dec.Source, asked)
	}
	if err := c.CheckEgress(dec); err == nil {
		t.Fatal("clear values allowed to a network filesystem")
	}
	// The environment stating it is on premises is honoured.
	dec, _ = c.Egress(map[string]Connection{"settlement": {Driver: "file", BasePath: base, Egress: "permitted"}}, "")
	if dec.Policy != "permitted" {
		t.Fatalf("stated permitted: %s (%s)", dec.Policy, dec.Source)
	}
	// A temporary directory of this host is a local disk.
	fsOfPath = real
	dec, _ = c.Egress(map[string]Connection{"settlement": {Driver: "file", BasePath: share}}, "")
	if dec.Policy != "permitted" {
		t.Fatalf("a temporary directory: %s (%s)", dec.Policy, dec.Source)
	}
}

// E-7 on the sealed export artio-run writes itself: a directory on its path
// that is a symbolic link is never written through.
func TestTheSealedFileIsNotWrittenThroughASymlink(t *testing.T) {
	base, outside := t.TempDir(), t.TempDir()
	if err := os.Symlink(outside, filepath.Join(base, "out")); err != nil {
		t.Fatal(err)
	}
	if _, _, err := openBeneath(base, filepath.FromSlash("out/x.sealed")); err == nil || !strings.Contains(err.Error(), "symbolic link") {
		t.Fatalf("opened through a symlink: %v", err)
	}
	d, name, err := openBeneath(base, filepath.FromSlash("real/deep/x.sealed"))
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if name != "x.sealed" {
		t.Fatal(name)
	}
	if entries, _ := os.ReadDir(outside); len(entries) != 0 {
		t.Fatalf("written outside the base: %v", entries)
	}
}
