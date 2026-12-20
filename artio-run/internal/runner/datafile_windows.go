//go:build windows

package runner

import (
	"os"
	"strings"

	"golang.org/x/sys/windows"
)

// openNoFollow opens path for reading. Windows follows a reparse point
// (symlink, junction, mount point) while opening; openedPath then says where
// the handle really is, and dataFileWithin judges that.
func openNoFollow(path string) (*os.File, error) {
	return os.Open(path) // #nosec G304 -- path is a -marker data_file being checked against the feed (dataFileWithin); read only
}

// FILE_NAME_NORMALIZED | VOLUME_NAME_DOS, both 0 (fileapi.h).
const fileNameNormalizedDOS = 0

// openedPath is the final path of an open handle, every reparse point
// resolved, as a DOS path (\\?\C:\x -> C:\x, \\?\UNC\h\s -> \\h\s).
func openedPath(f *os.File) (string, bool) {
	h := windows.Handle(f.Fd())
	buf := make([]uint16, windows.MAX_LONG_PATH)
	n, err := windows.GetFinalPathNameByHandle(h, &buf[0], uint32(len(buf)), fileNameNormalizedDOS)
	if err != nil || n == 0 || int(n) >= len(buf) {
		return "", false
	}
	p := windows.UTF16ToString(buf[:n])
	switch {
	case strings.HasPrefix(p, `\\?\UNC\`):
		p = `\\` + p[len(`\\?\UNC\`):]
	case strings.HasPrefix(p, `\\?\`):
		p = p[len(`\\?\`):]
	}
	return p, true
}
