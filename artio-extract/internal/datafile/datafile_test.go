package datafile

import (
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
)

// reset forgets the handed-over file and closes it. Registered after
// t.TempDir, so it runs first: Windows will not remove an open file.
func reset() {
	mu.Lock()
	if base != nil {
		base.Close()
	}
	adopted, base, info = "", nil, nil
	mu.Unlock()
}

// Once a file is handed over, its path is never opened again: replacing the
// file at the path, even with one of the same size, changes nothing read.
func TestTheHandedOverFileIsWhatIsRead(t *testing.T) {
	dir := t.TempDir()
	t.Cleanup(reset)
	path := filepath.Join(dir, "data.dat")
	if err := os.WriteFile(path, []byte("PINNED-CONTENT"), 0o600); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := Adopt(path, f); err != nil {
		t.Fatal(err)
	}
	// Swapped in at the path after the handover.
	evil := filepath.Join(dir, "evil.dat")
	if err := os.WriteFile(evil, []byte("SWAPPED-IN-XXX"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(evil, path); err != nil && runtime.GOOS != "windows" {
		// Windows refuses to replace a file another handle has open, which
		// is the same protection; elsewhere the swap must succeed.
		t.Fatal(err)
	}

	// Concurrent readers, each with its own offset.
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r, err := Open(path)
			if err != nil {
				t.Error(err)
				return
			}
			defer r.Close()
			b, err := io.ReadAll(r)
			if err != nil || string(b) != "PINNED-CONTENT" {
				t.Errorf("read %q, %v", b, err)
			}
		}()
	}
	wg.Wait()

	r, _ := Open(path)
	if fi, err := r.Stat(); err != nil || fi.Size() != int64(len("PINNED-CONTENT")) {
		t.Fatalf("stat %v, %v", fi, err)
	}
	if _, err := r.Seek(7, io.SeekStart); err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(r)
	if string(b) != "CONTENT" {
		t.Fatalf("after seek: %q", b)
	}
	// Any other path is opened as itself.
	other, err := Open(filepath.Join(dir, "nope"))
	if err == nil {
		other.Close()
		t.Fatal("opened a missing file")
	}
}

func TestOnlyARegularFileIsAdopted(t *testing.T) {
	t.Cleanup(reset)
	d, err := os.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if err := Adopt("x", d); err == nil {
		t.Fatal("a directory was adopted")
	}
}
