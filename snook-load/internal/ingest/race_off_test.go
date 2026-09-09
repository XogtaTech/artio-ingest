//go:build !race

package ingest

// raceEnabled says whether the race detector is instrumenting this build.
//
// It exists for one test. The detector allocates shadow state in proportion to
// allocation traffic, and the two rewrite strategies being compared differ in
// exactly that — so under -race the measurement is of the detector rather than
// of the working set.
const raceEnabled = false
