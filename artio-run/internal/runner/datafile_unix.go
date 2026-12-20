//go:build unix

package runner

import (
	"os"

	"golang.org/x/sys/unix"
)

// openNoFollow opens path for reading, refusing a symlink as its last
// element (ELOOP) and never blocking on a FIFO.
func openNoFollow(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0) // #nosec G304 -- path is a -marker data_file being checked against the feed (dataFileWithin); read only
}
