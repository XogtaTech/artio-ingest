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

// resolvePath is where path really is: the final path of a handle opened
// on it, every reparse point resolved. filepath.EvalSymlinks leaves mount
// points (junctions) alone and fails on some, so it is not used here.
func resolvePath(path string) (string, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return "", err
	}
	// No access rights beyond attributes; backup semantics opens a directory.
	h, err := windows.CreateFile(p, windows.FILE_READ_ATTRIBUTES,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE,
		nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS, 0)
	if err != nil {
		return "", &os.PathError{Op: "open", Path: path, Err: err}
	}
	defer windows.CloseHandle(h)
	final, ok := finalPath(h)
	if !ok {
		return "", &os.PathError{Op: "resolve", Path: path, Err: windows.ERROR_PATH_NOT_FOUND}
	}
	return final, nil
}

// openedPath is the final path of an open handle, every reparse point
// resolved, as a DOS path (\\?\C:\x -> C:\x, \\?\UNC\h\s -> \\h\s).
func openedPath(f *os.File) (string, bool) {
	return finalPath(windows.Handle(f.Fd()))
}

func finalPath(h windows.Handle) (string, bool) {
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
