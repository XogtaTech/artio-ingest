package fileextract

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// passthroughParquet creates dst 0600; the directory it makes for dst used to
// be 0755, which let every other user list it.
func TestPassthroughOutputDirectoryIsNotWorldReadable(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permission bits")
	}
	root := t.TempDir()
	src := filepath.Join(root, "in.parquet")
	if err := os.WriteFile(src, []byte("not parquet"), 0o600); err != nil {
		t.Fatal(err)
	}
	outDir := filepath.Join(root, "out", "orders")
	// The copy is not valid Parquet, so describing it fails; the directory
	// has been made by then, and its mode is what this test is about.
	_, _ = passthroughParquet(src, filepath.Join(outDir, "orders.parquet"))
	fi, err := os.Stat(outDir)
	if err != nil {
		t.Fatal(err)
	}
	if perm := fi.Mode().Perm(); perm&0o007 != 0 {
		t.Fatalf("output directory mode %o grants other users access; want none", perm)
	}
}
