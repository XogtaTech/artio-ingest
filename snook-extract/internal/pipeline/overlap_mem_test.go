package pipeline_test

import (
	"runtime"
	"sync/atomic"
	"testing"
	"time"
)

// What running three stages at once costs in memory. Peak HeapInuse is sampled
// rather than total allocation: the claim is about what is resident at once,
// and a streaming implementation racks up total allocation just as happily.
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
