//go:build !unix

package pipeline_test

import "time"

// rusage has no getrusage to read outside Unix; the benchmarks report zero
// CPU time there rather than not building.
func rusage() time.Duration { return 0 }
