//go:build !windows

package runner

import "path/filepath"

// resolvePath is path with every symlink resolved.
func resolvePath(path string) (string, error) { return filepath.EvalSymlinks(path) }
