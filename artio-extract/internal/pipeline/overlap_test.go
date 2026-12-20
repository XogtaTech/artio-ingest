package pipeline_test

import (
	"errors"
	"fmt"
	"io"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- test-only: math/rand/v2 only jitters the fake jobs' sleep durations in this overlap test
	"math/rand/v2"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// A faster pipeline that writes different bytes is a bug with a benchmark
// attached. The shard limit rolls several files, so ordering is covered too.
//
// Run at the defaults, at four workers with eight in flight, and with every
// batch held for a random few milliseconds so they finish out of order and the
// reorder buffer, not luck, is what puts them back.
func TestOverlappedWritesExactlyWhatSerialWrites(t *testing.T) {
	schema, _, recs := buildBatches(t)
	tok := benchTokenizer(t)

	const limit = 4 << 20 // 4MiB, so the writer rolls rather than writing one file

	run := func(dir string, overlap bool, opt *pipeline.Options, jitter bool) ([]pipeline.Shard, int64) {
		t.Helper()
		sink, err := pipeline.NewSink(dir, "part")
		if err != nil {
			t.Fatalf("sink: %v", err)
		}
		w := pipeline.NewShardedWriter(sink, schema, limit)
		r := &benchReader{schema: schema, recs: recs}
		var stages []pipeline.Transform
		if jitter {
			stages = append(stages, jitterTransform{max: 4 * time.Millisecond})
		}
		if s := pipeline.NewTokenize(tok); s != nil {
			stages = append(stages, s)
		}
		if jitter {
			stages = append(stages, jitterTransform{max: 2 * time.Millisecond})
		}
		var rows int64
		switch {
		case !overlap:
			rows, err = pipeline.RunSerial(r, stages, w)
		case opt != nil:
			rows, err = pipeline.RunWith(r, stages, w, *opt)
		default:
			rows, err = pipeline.Run(r, stages, w)
		}
		if err != nil {
			t.Fatalf("run(overlap=%v): %v", overlap, err)
		}
		return w.Shards(), rows
	}

	serial, serialRows := run(t.TempDir(), false, nil, false)
	if serialRows != benchRows*benchBatches {
		t.Fatalf("rows lost: got %d, want %d", serialRows, benchRows*benchBatches)
	}
	if len(serial) < 2 {
		t.Fatalf("only %d shard(s); the limit is not exercising the roll", len(serial))
	}

	four := pipeline.Options{TransformWorkers: 4, InFlight: 8}
	one := pipeline.Options{TransformWorkers: 1, InFlight: 1}
	for _, tc := range []struct {
		name   string
		opt    *pipeline.Options
		jitter bool
	}{
		{"defaults", nil, false},
		{"workers=1,in-flight=1", &one, false},
		{"workers=4,in-flight=8", &four, false},
		{"workers=4,in-flight=8,jittered", &four, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			overlapped, overlappedRows := run(t.TempDir(), true, tc.opt, tc.jitter)
			if serialRows != overlappedRows {
				t.Fatalf("rows differ: serial %d, overlapped %d", serialRows, overlappedRows)
			}
			if len(serial) != len(overlapped) {
				t.Fatalf("shard count differs: serial %d, overlapped %d", len(serial), len(overlapped))
			}
			for i := range serial {
				s, o := serial[i], overlapped[i]
				if s.SHA256 != o.SHA256 || s.Bytes != o.Bytes || s.Rows != o.Rows {
					t.Fatalf("shard %d differs:\n  serial     %d rows %d bytes %s\n  overlapped %d rows %d bytes %s",
						i, s.Rows, s.Bytes, s.SHA256, o.Rows, o.Bytes, o.SHA256)
				}
			}
		})
	}
}

// Holds each batch for a random time up to max, so concurrent batches finish
// out of read order. Safe for concurrent use: math/rand/v2's top-level
// functions are.
type jitterTransform struct{ max time.Duration }

func (jitterTransform) Name() string { return "jitter" }
func (j jitterTransform) Apply(rec arrow.Record) (arrow.Record, error) {
	time.Sleep(time.Duration(rand.Int64N(int64(j.max) + 1)))
	return rec, nil
}

// A transform failing on one batch while others are being transformed on
// other workers: the failure surfaces naming the stage and the earliest
// failing batch, every record is released (the checked allocator ends at
// zero), the reader is not left blocked, and the writer is closed exactly
// once.
func TestConcurrentTransformFailureReleasesEverything(t *testing.T) {
	for _, tc := range []struct {
		name   string
		failAt []int64
		want   string
	}{
		{"one batch", []int64{7}, "batch 7"},
		// The later one usually fails first in wall time; the earlier one is
		// still the error, because it is the one RunSerial would report.
		{"earliest of two", []int64{5, 9}, "batch 5"},
		{"first batch", []int64{0}, "batch 0"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			mem := memory.NewCheckedAllocator(memory.NewGoAllocator())
			r := newSeqReader(mem, 40, 256)
			fail := map[int64]bool{}
			for _, k := range tc.failAt {
				fail[k] = true
			}
			stages := []pipeline.Transform{
				// A new record per batch, holding the source's buffers: one
				// not released shows up as a leak.
				sliceTransform{},
				jitterTransform{max: 3 * time.Millisecond},
				&seqFailTransform{fail: fail, early: 5 * time.Millisecond},
			}
			w := &countingWriter{}
			_, err := pipeline.RunWith(r, stages, w,
				pipeline.Options{TransformWorkers: 4, InFlight: 8})
			if err == nil {
				t.Fatal("expected a failure, got none")
			}
			if !strings.Contains(err.Error(), "explode: ") || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q, want the explode stage and %s", err, tc.want)
			}
			if w.closed != 1 {
				t.Fatalf("writer closed %d times, want exactly 1", w.closed)
			}
			_ = r.Close()
			mem.AssertSize(t, 0)
		})
	}
}

// Builds a fresh record per Next from the given allocator, numbered by its
// first value, and releases it on the following Next — which is what the
// ownership rule on Reader.Next permits and what the Parquet source does.
type seqReader struct {
	mem     memory.Allocator
	schema  *arrow.Schema
	batches int
	rows    int
	n       int
	last    arrow.Record
}

func newSeqReader(mem memory.Allocator, batches, rows int) *seqReader {
	return &seqReader{
		mem:     mem,
		schema:  arrow.NewSchema([]arrow.Field{{Name: "n", Type: arrow.PrimitiveTypes.Int64}}, nil),
		batches: batches, rows: rows,
	}
}

func (r *seqReader) Schema() *arrow.Schema    { return r.schema }
func (r *seqReader) Fields() []manifest.Field { return nil }
func (r *seqReader) Close() error {
	if r.last != nil {
		r.last.Release()
		r.last = nil
	}
	return nil
}
func (r *seqReader) Next() (arrow.Record, error) {
	if r.last != nil {
		r.last.Release()
		r.last = nil
	}
	if r.n >= r.batches {
		return nil, io.EOF
	}
	b := array.NewInt64Builder(r.mem)
	defer b.Release()
	for i := 0; i < r.rows; i++ {
		b.Append(int64(r.n))
	}
	col := b.NewArray()
	defer col.Release()
	r.last = array.NewRecord(r.schema, []arrow.Array{col}, int64(r.rows))
	r.n++
	return r.last, nil
}

// Returns a new record over the same buffers.
type sliceTransform struct{}

func (sliceTransform) Name() string { return "slice" }
func (sliceTransform) Apply(rec arrow.Record) (arrow.Record, error) {
	return rec.NewSlice(0, rec.NumRows()), nil
}

// Fails the batches named in fail, by the number seqReader put in them. A
// failing batch waits a little first, so later batches are in flight — and
// in the two-failure case, so the later one tends to fail first.
type seqFailTransform struct {
	fail  map[int64]bool
	early time.Duration
}

func (f *seqFailTransform) Name() string { return "explode" }
func (f *seqFailTransform) Apply(rec arrow.Record) (arrow.Record, error) {
	k := rec.Column(0).(*array.Int64).Value(0)
	if f.fail[k] {
		if k == minKey(f.fail) && len(f.fail) > 1 {
			time.Sleep(f.early)
		}
		return nil, fmt.Errorf("refused batch %d", k)
	}
	return rec, nil
}

func minKey(m map[int64]bool) int64 {
	lo := int64(1 << 62)
	for k := range m {
		lo = min(lo, k)
	}
	return lo
}

// Each stage's failure must survive the move off the straight line: named
// stage, run stopped, writer closed exactly once.
func TestOverlappedPropagatesEachStagesFailure(t *testing.T) {
	schema, _, recs := buildBatches(t)

	for _, tc := range []struct {
		name string
		want string
		make func() (pipeline.Reader, []pipeline.Transform, *countingWriter)
	}{
		{
			name: "read", want: "read: ",
			make: func() (pipeline.Reader, []pipeline.Transform, *countingWriter) {
				return &failReader{schema: schema, recs: recs, at: 2}, nil, &countingWriter{}
			},
		},
		{
			name: "transform", want: "explode: ",
			make: func() (pipeline.Reader, []pipeline.Transform, *countingWriter) {
				return &benchReader{schema: schema, recs: recs},
					[]pipeline.Transform{&failTransform{at: 2}}, &countingWriter{}
			},
		},
		{
			name: "write", want: "write: ",
			make: func() (pipeline.Reader, []pipeline.Transform, *countingWriter) {
				return &benchReader{schema: schema, recs: recs}, nil, &countingWriter{failAt: 2}
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r, stages, w := tc.make()
			_, err := pipeline.Run(r, stages, w)
			if err == nil {
				t.Fatal("expected a failure, got none")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q does not name the %s stage", err, tc.name)
			}
			if w.closed != 1 {
				t.Fatalf("writer closed %d times, want exactly 1", w.closed)
			}
		})
	}
}

// A source that fails part way through, which is the case a spill exists for.
type failReader struct {
	schema *arrow.Schema
	recs   []arrow.Record
	at, n  int
}

func (r *failReader) Schema() *arrow.Schema    { return r.schema }
func (r *failReader) Fields() []manifest.Field { return nil }
func (r *failReader) Close() error             { return nil }
func (r *failReader) Next() (arrow.Record, error) {
	if r.n == r.at {
		return nil, errors.New("connection reset")
	}
	if r.n >= len(r.recs) {
		return nil, io.EOF
	}
	rec := r.recs[r.n]
	r.n++
	return rec, nil
}

// Counted atomically: Run applies transforms to several batches at once.
type failTransform struct {
	at int64
	n  atomic.Int64
}

func (f *failTransform) Name() string { return "explode" }
func (f *failTransform) Apply(rec arrow.Record) (arrow.Record, error) {
	if f.n.Add(1) == f.at {
		return nil, errors.New("refused")
	}
	return rec, nil
}

// Counts closes: closing twice and never are both defects that look like
// success.
type countingWriter struct {
	failAt, n, closed int
}

func (c *countingWriter) Write(arrow.Record) error {
	c.n++
	if c.failAt != 0 && c.n == c.failAt {
		return fmt.Errorf("disk full")
	}
	return nil
}
func (c *countingWriter) Close() error { c.closed++; return nil }
