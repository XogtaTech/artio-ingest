package pipeline_test

import (
	"runtime"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// What running stages at once costs in memory. Peak HeapInuse is sampled
// rather than total allocation: the claim is about what is resident at once,
// and a streaming implementation racks up total allocation just as happily.
//
// The claim is that the cost is bounded by InFlight, not by how far a fast
// worker can run ahead of a slow one. So the overlapped peak must stay within
// serial plus a few copies of a batch per batch in flight. Generous on
// purpose: HeapInuse includes garbage the collector has not yet reached.
//
// Each figure is the median of three runs. Where a sampled peak lands depends
// on when the collector's cycles fire relative to the sampler, and on a
// Windows runner one run of an unchanged configuration read +7% and the next
// +32%. One run's peak measures the collector's timing as much as the
// pipeline; the median of three measures the pipeline.
func TestOverlapMemoryCost(t *testing.T) {
	schema, _, recs := buildBatches(t)
	tok := benchTokenizer(t)

	peak := func(run func()) uint64 {
		runtime.GC()
		var hi atomic.Uint64
		stop := make(chan struct{})
		done := make(chan struct{})
		go func() {
			defer close(done)
			var ms runtime.MemStats
			for {
				select {
				case <-stop:
					return
				default:
				}
				runtime.ReadMemStats(&ms)
				for {
					cur := hi.Load()
					if ms.HeapInuse <= cur || hi.CompareAndSwap(cur, ms.HeapInuse) {
						break
					}
				}
				// ReadMemStats stops the world. Sampling it in a tight loop
				// measures the sampler rather than the run.
				time.Sleep(time.Millisecond)
			}
		}()
		run()
		close(stop)
		<-done
		return hi.Load()
	}

	// What one batch's tokenized output costs: the protected columns rebuilt.
	var batchBytes uint64
	for i, f := range schema.Fields() {
		if slices.Contains(benchProtected, f.Name) {
			for _, b := range recs[0].Column(i).Data().Buffers() {
				if b != nil {
					batchBytes += uint64(b.Len())
				}
			}
		}
	}

	median := func(run func()) uint64 {
		var got [3]uint64
		for i := range got {
			got[i] = peak(run)
		}
		slices.Sort(got[:])
		return got[1]
	}

	serial := median(func() { runOnce(t, recs, schema, tok, t.TempDir(), false) })
	for _, opt := range []pipeline.Options{
		{}, // auto
		{TransformWorkers: 4, InFlight: 8},
	} {
		res := opt.Resolved()
		overlapped := median(func() { runOnceWith(t, recs, schema, tok, t.TempDir(), opt) })
		t.Logf("median peak HeapInuse of 3 runs (workers=%d in-flight=%d): serial %.1f MiB, overlapped %.1f MiB (%+.1f%%)",
			res.TransformWorkers, res.InFlight,
			float64(serial)/(1<<20), float64(overlapped)/(1<<20),
			100*(float64(overlapped)-float64(serial))/float64(serial))

		// Per batch in flight: its output, the transform's working copies of
		// the protected values, and the same again as uncollected garbage.
		bound := serial + uint64(res.InFlight)*8*batchBytes + 32<<20
		if overlapped > bound {
			t.Errorf("workers=%d in-flight=%d: peak %.1f MiB exceeds the in-flight bound %.1f MiB "+
				"(serial %.1f MiB, %.1f MiB per batch)",
				res.TransformWorkers, res.InFlight, float64(overlapped)/(1<<20), float64(bound)/(1<<20),
				float64(serial)/(1<<20), float64(batchBytes)/(1<<20))
		}
	}
}

// runOnceWith is runOnce through RunWith at the given options.
func runOnceWith(tb testing.TB, recs []arrow.Record, schema *arrow.Schema, tok pipeline.Tokenizer, dir string, opt pipeline.Options) int64 {
	tb.Helper()
	sink, err := pipeline.NewSink(dir, "part")
	if err != nil {
		tb.Fatalf("sink: %v", err)
	}
	w := pipeline.NewShardedWriter(sink, schema, pipeline.ShardBytes)
	r := &benchReader{schema: schema, recs: recs, delay: sourceDelay}
	var stages []pipeline.Transform
	if t := pipeline.NewTokenize(tok); t != nil {
		stages = append(stages, t)
	}
	rows, err := pipeline.RunWith(r, stages, w, opt)
	if err != nil {
		tb.Fatalf("run: %v", err)
	}
	return rows
}
