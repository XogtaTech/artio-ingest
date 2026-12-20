//go:build !linux && !windows

package runner

import "os"

// openedPath cannot ask the platform where an open file is; dataFileWithin
// relies on the resolved path and the file's identity instead.
func openedPath(*os.File) (string, bool) { return "", false }
