package pipeline

import "os"

// createPrivate makes a file the owner can read and nobody else can.
//
// os.Create opens at 0666 before umask, which on an ordinary host lands at
// 0644. Every file this is used for holds extracted rows — the whole dataset,
// every column, before anything downstream has had a chance to protect it —
// and they are written wherever -out points rather than inside a private
// directory that would cover for the mode.
//
// So on a shared host every dataset the platform extracted was readable by
// every local user. Not through a bug in the pipeline: through the default of
// the function used to make the file.
//
// A deployment that genuinely needs another account to read these should widen
// it deliberately, which is a decision somebody makes rather than one nobody
// made.
func createPrivate(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDWR|os.O_CREATE|os.O_TRUNC, 0o600) // #nosec G304 -- path is an output shard under the -out destination (fileSink.Create) or NewParquetWriter's target; created owner-only 0600
}
