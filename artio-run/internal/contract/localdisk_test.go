package contract

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/localfs"
)

// Pentest 2026-12-21, B-01: a local lake path was local by its spelling
// (LocalPath), so a warehouse that is, or is a symlink to, a network or FUSE
// mount received classified values in the clear by default. Only a local
// disk counts now; the path, or its nearest existing parent, is inspected.
func TestALocalWarehouseOnANetworkFilesystemIsProtected(t *testing.T) {
	resetEgress(t)
	real := fsOfPath
	t.Cleanup(func() { fsOfPath = real })
	wh := filepath.Join(t.TempDir(), "lake", "not-yet")
	var asked string
	fsOfPath = func(p string) (localfs.FS, error) {
		asked = p
		return localfs.FS{Name: "nfs", Network: true}, nil
	}
	lake := map[string]any{"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "file://" + filepath.ToSlash(wh),
		"properties": map[string]string{"uri": "http://localhost:8182"},
	}}
	c := loadWithTokenization(t, "", lake)
	d, err := c.Egress()
	if err != nil {
		t.Fatal(err)
	}
	if d.Policy != EgressProtected || asked == "" || !strings.Contains(d.Source+destSources(d), "nfs") {
		t.Fatalf("a warehouse on nfs resolved as %+v (asked %q)", d, asked)
	}
	// The same lake on a local disk is permitted.
	fsOfPath = real
	c = loadWithTokenization(t, "", lake)
	if d, _ := c.Egress(); d.Policy != EgressPermitted {
		t.Fatalf("a local warehouse resolved as %+v", d)
	}
}

func destSources(d EgressDecision) string {
	var s []string
	for _, x := range d.Destinations {
		s = append(s, x.Source)
	}
	return strings.Join(s, "; ")
}
