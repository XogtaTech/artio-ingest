package pipeline_test

import (
	"runtime"
	"runtime/metrics"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// What running stages at once costs in memory: the most that is live at one time, by the collector's own count at the end of a
// cycle, with one cycle after another. HeapInuse, which this measured before, includes garbage that no cycle has reached yet, so an
// unchanged configuration read a third more on a shared machine. Total allocation says nothing either: the claim is about what is
// held at once.
//
// Each figure is the least of three runs. What is allocated while a cycle runs counts as live too, and a slow machine has longer
// cycles: that only adds, and by chance. What the pipeline holds is there in each run.
//
// The claim is that the overlapped peak stays within serial plus a few copies of a batch per batch in flight. That no more batches
// than InFlight exist, however far a fast worker could run ahead, is counted in TestNoMoreBatchesThanInFlight.
//
// The bound leaves room for the transforms' own memory, so this finds what costs some 50 MiB more, as a buffer of several MiB for
// each batch in flight. It does not find a missing limit, nor outputs that are kept: all 40 of a run are 18 MiB. The other test does.
func TestOverlapMemoryCost(t *testing.T) {
	schema, _, recs := buildBatches(t)
	tok := benchTokenizer(t)

	peak := func(run func()) uint64 {
		live := []metrics.Sample{{Name: "/gc/heap/live:bytes"}}
		var hi uint64
		stop, done := make(chan struct{}), make(chan struct{})
		go func() {
			defer close(done)
			for {
				select {
				case <-stop:
					return
				default:
				}
				runtime.GC()
				metrics.Read(live)
				hi = max(hi, live[0].Value.Uint64())
			}
		}()
		run()
		close(stop)
		<-done
		return hi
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

	least := func(run func()) uint64 { return min(peak(run), peak(run), peak(run)) }

	serial := least(func() { runOnce(t, recs, schema, tok, t.TempDir(), false) })
	for _, opt := range []pipeline.Options{
		{}, // auto
		{TransformWorkers: 4, InFlight: 8},
	} {
		res := opt.Resolved()
		overlapped := least(func() { runOnceWith(t, recs, schema, tok, t.TempDir(), opt) })
		t.Logf("peak live heap, the least of 3 runs (workers=%d in-flight=%d): serial %.1f MiB, overlapped %.1f MiB (%+.1f%%)",
			res.TransformWorkers, res.InFlight,
			float64(serial)/(1<<20), float64(overlapped)/(1<<20),
			100*(float64(overlapped)-float64(serial))/float64(serial))

		// Per batch in flight: its output, the transform's working copies of
		// the protected values, and what each worker keeps for itself.
		bound := serial + uint64(res.InFlight)*8*batchBytes + 32<<20
		if overlapped > bound {
			t.Errorf("workers=%d in-flight=%d: peak %.1f MiB exceeds the in-flight bound %.1f MiB "+
				"(serial %.1f MiB, %.1f MiB per batch)",
				res.TransformWorkers, res.InFlight, float64(overlapped)/(1<<20), float64(bound)/(1<<20),
				float64(serial)/(1<<20), float64(batchBytes)/(1<<20))
		}
	}
}

// TestNoMoreBatchesThanInFlight counts the batches that were read and are not written yet, with a writer that is slower than
// everything before it, and with a first batch that holds up all the others. Afterwards nothing of any batch is held.
func TestNoMoreBatchesThanInFlight(t *testing.T) {
	opt := pipeline.Options{TransformWorkers: 4, InFlight: 8}
	var here, most atomic.Int64
	mem := memory.NewCheckedAllocator(memory.NewGoAllocator())
	r := &countedReader{seqReader: newSeqReader(mem, 100, 4), here: &here, most: &most}
	w := &slowWriter{here: &here}
	if _, err := pipeline.RunWith(r, []pipeline.Transform{slowFirst{}, sliceTransform{}}, w, opt); err != nil {
		t.Fatal(err)
	}
	_ = r.Close()
	mem.AssertSize(t, 0)
	if here.Load() != 0 {
		t.Errorf("%d batches were read and not written", here.Load())
	}
	if got := most.Load(); got > int64(opt.InFlight) || got < 2 {
		t.Errorf("%d batches existed at once, with %d allowed in flight", got, opt.InFlight)
	}
}

type countedReader struct {
	*seqReader
	here, most *atomic.Int64
}

func (r *countedReader) Next() (arrow.Record, error) {
	rec, err := r.seqReader.Next()
	if err == nil {
		r.most.Store(max(r.most.Load(), r.here.Add(1))) // the one reader is the only one that stores
	}
	return rec, err
}

type slowWriter struct{ here *atomic.Int64 }

func (w *slowWriter) Write(arrow.Record) error {
	time.Sleep(time.Millisecond)
	w.here.Add(-1)
	return nil
}
func (*slowWriter) Close() error { return nil }

type slowFirst struct{}

func (slowFirst) Name() string { return "slow-first" }
func (slowFirst) Apply(rec arrow.Record) (arrow.Record, error) {
	if rec.Column(0).(*array.Int64).Value(0) == 0 {
		time.Sleep(50 * time.Millisecond)
	}
	return rec, nil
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
