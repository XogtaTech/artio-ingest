package pipeline_test

import (
	"runtime"
	"sync/atomic"
	"testing"
	"time"
)

// What running three stages at once costs in memory.
//
// Overlapping means more than one batch is resident: the reader may be filling
// one while the tokenizer holds another and the writer a third. ShardBytes is a
// budget somebody set deliberately, so the speed is only worth having if the
// residency it buys is bounded and small.
//
// Peak HeapInuse is sampled rather than total allocation, for the reason
// snook-load's own harness gives: `-benchmem` reports what a run allocated over
// its whole life, which a streaming implementation racks up just as happily as
// a buffering one. The claim here is about how much is resident at once, so
// that is what is measured.
func TestOverlapMemoryCost(t *testing.T) {
	schema, _, recs := buildBatches(t)
	tok := benchTokenizer(t)

	peak := func(overlap bool) uint64 {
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
		runOnce(t, recs, schema, tok, t.TempDir(), overlap)
		close(stop)
		<-done
		return hi.Load()
	}

	serial := peak(false)
	overlapped := peak(true)
	t.Logf("peak HeapInuse: serial %.1f MiB, overlapped %.1f MiB (%+.1f%%)",
		float64(serial)/(1<<20), float64(overlapped)/(1<<20),
		100*(float64(overlapped)-float64(serial))/float64(serial))
}
