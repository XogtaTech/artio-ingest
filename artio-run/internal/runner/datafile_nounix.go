//go:build !unix && !windows

package runner

import "os"

func openNoFollow(path string) (*os.File, error) {
	return os.Open(path) // #nosec G304 -- path is a -marker data_file being checked against the feed (dataFileWithin); read only
}
