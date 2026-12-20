package runner

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// dataFileWithin refuses a data file the contract could not have read
// anyway. The control file is the sender's, so the name in it is kept to the
// feed: beside the control file, or the contract's own source (its pattern,
// or the path itself). An absolute path elsewhere, or one climbing out with
// .., is refused rather than ingested.
//
// The name is judged twice: as written, and with every link resolved
// (resolvePath)
// against the landing directory and the source resolved the same way, so a
// link planted in the landing directory cannot reach outside the feed. The
// file is then opened once, without following a link in its last element,
// and the opened file is checked: where the platform can say where an open
// file really is (Linux, Windows, where this also covers junctions and other
// reparse points), that place must be within the feed too; everywhere, it
// must be the file the resolved path names. Its identity is pinned, and
// every later open of the data file must find the same file.
func (m *Marker) dataFileWithin(source string) error {
	if m.DataFile == "" {
		return nil
	}
	refuse := func(format string, args ...any) error {
		return fmt.Errorf("marker %s: data file %s "+format, append([]any{m.Path, m.DataFile}, args...)...)
	}
	if !inFeed(absPath(m.DataFile), absPath(filepath.Dir(m.Path)), absSource(source)) {
		return refuse("is neither beside the control file nor matched by the contract's source %q", source)
	}
	resolved, err := resolvePath(m.DataFile)
	if err != nil {
		return refuse("cannot be resolved: %w", err)
	}
	resolved = absPath(resolved)
	dir, src := resolvedDir(filepath.Dir(m.Path)), resolvedSource(source)
	if !inFeed(resolved, dir, src) {
		return refuse("resolves to %s, which is neither beside the control file nor matched by the contract's source %q", resolved, source)
	}
	f, err := openNoFollow(resolved)
	if err != nil {
		return refuse("cannot be opened: %w", err)
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return refuse("cannot be read: %w", err)
	}
	if !info.Mode().IsRegular() {
		return refuse("is not a regular file (%s)", info.Mode().Type())
	}
	if real, ok := openedPath(f); ok && !inFeed(absPath(real), dir, src) {
		return refuse("opens %s, which is neither beside the control file nor matched by the contract's source %q", real, source)
	}
	if now, err := os.Stat(resolved); err != nil || !sameFile(info, now) {
		return refuse("changed while it was checked")
	}
	m.resolved, m.pinned = resolved, info
	return nil
}

// open opens a data file for reading. The data file dataFileWithin admitted
// is opened without following a link in its last element and must be the
// same file it pinned: one swapped in after the check is refused, not read.
func (m *Marker) open(path string) (*os.File, error) {
	if m.pinned == nil || path != m.resolved {
		return os.Open(path) // #nosec G304 -- path is the run's landed file: -source-file or a match of the contract's source pattern; read only
	}
	f, err := openNoFollow(path)
	if err != nil {
		return nil, fmt.Errorf("marker %s: data file %s: %w", m.Path, path, err)
	}
	info, err := f.Stat()
	if err != nil || !sameFile(info, m.pinned) {
		f.Close()
		return nil, fmt.Errorf("marker %s: data file %s is not the file that was checked; it was replaced after the check", m.Path, path)
	}
	return f, nil
}

// stillPinned says whether the admitted data file is still the file that was
// checked: around the extract, which opens it by path.
func (m *Marker) stillPinned() error {
	if m == nil || m.pinned == nil {
		return nil
	}
	f, err := m.open(m.resolved)
	if err != nil {
		return err
	}
	return f.Close()
}

// inFeed says whether df (absolute) is under dir or is the contract's source
// (a path, or a pattern it matches).
func inFeed(df, dir, source string) bool {
	if rel, err := filepath.Rel(dir, df); err == nil && rel != "." &&
		rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return true
	}
	if source != "" {
		if df == source {
			return true
		}
		if ok, err := filepath.Match(source, df); err == nil && ok {
			return true
		}
	}
	return false
}

func absPath(p string) string {
	if a, err := filepath.Abs(p); err == nil {
		return a
	}
	return filepath.Clean(p)
}

func absSource(source string) string {
	if source == "" {
		return ""
	}
	return absPath(source)
}

// resolvedDir is dir with its symlinks resolved, or as written when it
// cannot be.
func resolvedDir(dir string) string {
	if r, err := resolvePath(dir); err == nil {
		return absPath(r)
	}
	return absPath(dir)
}

// resolvedSource is the contract's source with symlinks resolved: a path as
// itself, a pattern by its directory (the last element is the pattern).
func resolvedSource(source string) string {
	if source == "" {
		return ""
	}
	if !isPattern(source) {
		if r, err := resolvePath(source); err == nil {
			return absPath(r)
		}
		return absPath(source)
	}
	return filepath.Join(resolvedDir(filepath.Dir(source)), filepath.Base(source))
}

// sameFile says whether two stats are of the same, unchanged file. The file
// identity alone is not enough: a file deleted and replaced can be given the
// freed inode at once. So the size, the modification time and, where the
// platform has one, the change time (which no caller can set) must agree too.
func sameFile(a, b os.FileInfo) bool {
	return os.SameFile(a, b) && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime()) &&
		changeTime(a) == changeTime(b)
}
