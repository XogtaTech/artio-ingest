//go:build !linux && !darwin

package runner

import "os"

// changeTime is not read here; identity, size and modification time decide.
func changeTime(os.FileInfo) int64 { return 0 }
