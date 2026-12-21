//go:build unix

package datafile

import (
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// -data-fd names a descriptor this process inherited; FromDescriptor adopts
// it for the -data path.
func TestFromDescriptor(t *testing.T) {
	path := filepath.Join(t.TempDir(), "data.csv")
	t.Cleanup(reset)
	if err := os.WriteFile(path, []byte("a,b\n1,2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	fd, err := syscall.Dup(int(f.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	if err := FromDescriptor(path, uint64(fd)); err != nil {
		t.Fatal(err)
	}
	// Another file swapped in at the path. (A change to the file itself is
	// artio-run's to catch, with the pin check after the step.)
	other := path + ".new"
	if err := os.WriteFile(other, []byte("x,y\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(other, path); err != nil {
		t.Fatal(err)
	}
	r, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(r)
	if string(b) != "a,b\n1,2\n" {
		t.Fatalf("read %q", b)
	}
	if p, ok := Adopted(); !ok || p != path {
		t.Fatalf("Adopted() = %q, %v", p, ok)
	}
}
