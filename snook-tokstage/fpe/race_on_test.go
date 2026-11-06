//go:build race

package fpe

// The race detector makes sync.Pool drop one put in four so that pooled
// objects are observed being reused across goroutines; a Get then allocates.
// Allocation counts are therefore only meaningful without it.
const raceDetector = true
