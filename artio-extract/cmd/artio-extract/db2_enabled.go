//go:build db2sql

package main

// DB2 support compiled in (CGO + IBM clidriver via go_ibm_db).
import (
	"os"
	"runtime"

	_ "github.com/ibmdb/go_ibm_db"
)

const db2Available = true

// IBM's clidriver seeds its crypto library (ICC) from the CPU's random-number
// source when it first connects, and on some AMD processors (an AMD Ryzen 7
// 7735HS, 2026-12-15) that loop never ends: the connect spins one core at 100%
// and never reaches the network. IBM's own db2cli does the same. ICC_TRNG=
// TRNG_ALT, IBM's alternative entropy source, makes that rare for a single
// connect, though not under many at once: AUTHENTICATION=SERVER in the
// connection string avoids the library altogether (docs/native-drivers.md).
// It is set only where nobody set it, and only on Linux, where it was seen;
// cgo carries os.Setenv into the C environment the driver reads.
func init() {
	if runtime.GOOS == "linux" && os.Getenv("ICC_TRNG") == "" {
		os.Setenv("ICC_TRNG", "TRNG_ALT")
	}
}
