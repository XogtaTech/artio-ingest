package fileextract

import "os"

// createPrivate makes a file the owner can read and nobody else can.
//
// The same reasoning as pipeline.createPrivate, and duplicated rather than
// shared because a two-line helper is not worth a dependency between two
// packages that otherwise have none. What it guards here is a copy of the
// source file, which is the source data by definition.
func createPrivate(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o600) // #nosec G304 -- path is the -out flag of `artio-extract files` (or its temp file); created owner-only 0600
}
