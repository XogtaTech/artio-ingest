package ingest

import (
	"sort"
	"strconv"
)

// Which shards a merge actually touches.
//
// A copy-on-write upsert rewrites whole data files, so what it costs is decided
// entirely by how many files the batch is judged to touch. That judgement used
// to be one interval — the batch's lowest key to its highest — tested against
// each file's bounds. On a batch whose keys sit close together that is exact.
// On one with a single distant key it covers everything in between, and a merge
// of two rows rewrites the table.
//
// This is the same error the extract splitter was built to remove, a layer
// further down: reasoning about a key space from its extremes rather than from
// where the keys actually are. The answer is the same one. Keep the runs the
// keys form, and test a file against those.

// maxIntervals bounds the work. Every file is tested against every interval, so
// an unbounded list would turn a large batch into a slow plan — and the
// precision gained past a few thousand runs is small, because a batch dense
// enough to need more is dense enough that little prunes anyway.
const maxIntervals = 4096

// interval is an inclusive range of key values, in whichever representation the
// column uses. Only one pair is meaningful, chosen by isInt.
type interval struct {
	loInt, hiInt int64
	loStr, hiStr string
}

// columnRanges is where one key column's values actually are, as sorted
// disjoint intervals rather than a single span.
type columnRanges struct {
	isInt     bool
	intervals []interval
	// present is false when the batch gave no usable values for the column, in
	// which case it can exclude nothing and is skipped.
	present bool
}

// buildRanges turns the distinct values of one key column into intervals.
func buildRanges(values map[string]struct{}) columnRanges {
	if len(values) == 0 {
		return columnRanges{}
	}

	// Integers where every value parses, strings otherwise. A column with a
	// mix is treated as strings, which is what the bounds comparison does too.
	ints := make([]int64, 0, len(values))
	allInt := true
	for v := range values {
		iv, err := strconv.ParseInt(v, 10, 64)
		if !allInt || err != nil {
			allInt = false
			break
		}
		ints = append(ints, iv)
	}

	if allInt {
		sort.Slice(ints, func(i, j int) bool { return ints[i] < ints[j] })
		// Consecutive keys become one interval: an id range with no holes is a
		// single run, which is both exact and cheap.
		out := []interval{{loInt: ints[0], hiInt: ints[0]}}
		for _, v := range ints[1:] {
			last := &out[len(out)-1]
			if v == last.hiInt || v == last.hiInt+1 {
				last.hiInt = v
				continue
			}
			out = append(out, interval{loInt: v, hiInt: v})
		}
		return columnRanges{isInt: true, intervals: capIntervals(out, true), present: true}
	}

	strs := make([]string, 0, len(values))
	for v := range values {
		strs = append(strs, v)
	}
	sort.Strings(strs)
	out := make([]interval, 0, len(strs))
	for _, v := range strs {
		out = append(out, interval{loStr: v, hiStr: v})
	}
	return columnRanges{intervals: capIntervals(out, false), present: true}
}

// capIntervals merges neighbours until the list fits, closing the smallest gaps
// first so the intervals that survive are the ones that exclude the most.
//
// Merging is always safe: a wider interval prunes less, never wrongly. The only
// cost of getting this wrong is a file rewritten that need not have been.
func capIntervals(in []interval, isInt bool) []interval {
	if len(in) <= maxIntervals {
		return in
	}
	if !isInt {
		// No meaningful distance between strings, so fold neighbours evenly.
		step := (len(in) + maxIntervals - 1) / maxIntervals
		out := make([]interval, 0, maxIntervals)
		for i := 0; i < len(in); i += step {
			end := i + step - 1
			if end >= len(in) {
				end = len(in) - 1
			}
			out = append(out, interval{loStr: in[i].loStr, hiStr: in[end].hiStr})
		}
		return out
	}

	// Close the narrowest gaps first: those are the merges that give away the
	// least selectivity.
	type gap struct {
		idx  int
		size int64
	}
	gaps := make([]gap, 0, len(in)-1)
	for i := 0; i+1 < len(in); i++ {
		gaps = append(gaps, gap{i, in[i+1].loInt - in[i].hiInt})
	}
	sort.Slice(gaps, func(i, j int) bool { return gaps[i].size < gaps[j].size })

	merge := make([]bool, len(in))
	for i := 0; i < len(gaps) && len(in)-i > maxIntervals; i++ {
		merge[gaps[i].idx] = true
	}
	out := make([]interval, 0, maxIntervals)
	cur := in[0]
	for i := 0; i+1 < len(in); i++ {
		if merge[i] {
			cur.hiInt = in[i+1].hiInt
			continue
		}
		out = append(out, cur)
		cur = in[i+1]
	}
	return append(out, cur)
}

// overlaps reports whether a file's bounds meet any of the batch's intervals.
//
// Binary search rather than a scan: this runs once per file per key column, and
// a plan over a large table with a large batch is the case that matters.
func (c columnRanges) overlaps(lo, hi int64, loS, hiS string) bool {
	if !c.present || len(c.intervals) == 0 {
		return true // nothing to exclude on
	}
	if c.isInt {
		// First interval whose end reaches the file's lower bound.
		i := sort.Search(len(c.intervals), func(i int) bool {
			return c.intervals[i].hiInt >= lo
		})
		return i < len(c.intervals) && c.intervals[i].loInt <= hi
	}
	i := sort.Search(len(c.intervals), func(i int) bool {
		return c.intervals[i].hiStr >= loS
	})
	return i < len(c.intervals) && c.intervals[i].loStr <= hiS
}
