//go:build darwin

package runner

import (
	"os"
	"syscall"
)

// changeTime is the inode change time, in nanoseconds; 0 when unknown.
func changeTime(fi os.FileInfo) int64 {
	if st, ok := fi.Sys().(*syscall.Stat_t); ok {
		return st.Ctimespec.Nano()
	}
	return 0
}
