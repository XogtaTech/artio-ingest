// Package datafile serves the extract's data file from the file artio-run
// opened and verified, when artio-run hands it over.
//
// artio-run checks a control file's data file (it is inside the feed, it is
// a regular file, and its identity is pinned), then opens it and passes the
// open file to artio-extract: an inherited descriptor on Unix, an inherited
// handle on Windows, named by -data-fd. From then on every read of the data
// path in this process goes to that open file, never to the path, so a file
// swapped in at the path and swapped back while the extract runs is never
// read. Each Open gets its own offset over the one file (positional reads),
// so the hash, the framing check and the decoders, some of them concurrent,
// do not disturb each other.
package datafile

import (
	"errors"
	"fmt"
	"io"
	"os"
	"sync"
)

// File is what a reader of the data file uses; *os.File is one.
type File interface {
	io.Reader
	io.ReaderAt
	io.Seeker
	io.Closer
	Stat() (os.FileInfo, error)
}

var (
	mu      sync.Mutex
	adopted string
	base    *os.File
	info    os.FileInfo
)

// Adopt serves path from f for the rest of the process. f must be a regular
// file; it stays open until the process exits. Its size is read now: the
// extract reads what was verified, not bytes appended after.
func Adopt(path string, f *os.File) error {
	if f == nil {
		return errors.New("datafile: no file to adopt")
	}
	fi, err := f.Stat()
	if err != nil {
		return fmt.Errorf("datafile: the data file handed over for %s cannot be read: %w", path, err)
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("datafile: the data file handed over for %s is not a regular file (%s)", path, fi.Mode().Type())
	}
	mu.Lock()
	defer mu.Unlock()
	if base != nil {
		return fmt.Errorf("datafile: a data file was already handed over (%s)", adopted)
	}
	adopted, base, info = path, f, fi
	return nil
}

// FromDescriptor adopts the descriptor (Unix) or handle (Windows) n, which
// the parent process opened, verified and let this process inherit, as the
// file served for path.
func FromDescriptor(path string, n uint64) error {
	f := os.NewFile(uintptr(n), path)
	if f == nil {
		return fmt.Errorf("datafile: -data-fd %d is not an open file", n)
	}
	return Adopt(path, f)
}

// Adopted says whether a data file was handed over, and for which path.
func Adopted() (string, bool) {
	mu.Lock()
	defer mu.Unlock()
	return adopted, base != nil
}

// Open opens path for reading: the handed-over file when path is the one it
// was handed over for, the path itself otherwise.
func Open(path string) (File, error) {
	mu.Lock()
	b, p, fi := base, adopted, info
	mu.Unlock()
	if b != nil && path == p {
		return &view{SectionReader: io.NewSectionReader(b, 0, fi.Size()), info: fi}, nil
	}
	return os.Open(path) // #nosec G304 -- path is a file this extract reads (-data and the files beside it); read only
}

// view is one reader over the handed-over file, with its own offset.
type view struct {
	*io.SectionReader
	info os.FileInfo
}

func (v *view) Stat() (os.FileInfo, error) { return v.info, nil }

// Close ends this view; the handed-over file stays open for the next.
func (v *view) Close() error { return nil }
