package pipeline

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// The shards in a local sink are written 0600; the directory NewSink makes
// for them used to be 0755, which let every other user list the dataset.
func TestNewSinkDirectoryIsNotWorldReadable(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permission bits")
	}
	dir := filepath.Join(t.TempDir(), "landing", "orders")
	if _, err := NewSink(dir, "orders"); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	if perm := fi.Mode().Perm(); perm&0o007 != 0 {
		t.Fatalf("sink directory mode %o grants other users access; want none", perm)
	}
}
