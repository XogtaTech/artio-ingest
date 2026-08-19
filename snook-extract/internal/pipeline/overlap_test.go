package pipeline_test

import (
	"errors"
	"fmt"
	"io"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/XogtaTech/snook-extract/internal/manifest"
	"github.com/XogtaTech/snook-extract/internal/pipeline"
)

// A faster pipeline that writes different bytes is not a faster pipeline, it is
// a bug with a benchmark attached. The shard limit here is small enough that
// the writer rolls several times, so the comparison covers the ordering too:
// batches reaching the writer out of order would put the same rows in different
// files and every digest below would differ.
func TestOverlappedWritesExactlyWhatSerialWrites(t *testing.T) {
	schema, _, recs := buildBatches(t)
	tok := benchTokenizer(t)

	const limit = 4 << 20 // 4MiB, so the writer rolls rather than writing one file

	run := func(dir string, overlap bool) ([]pipeline.Shard, int64) {
		t.Helper()
		sink, err := pipeline.NewSink(dir, "part")
		if err != nil {
			t.Fatalf("sink: %v", err)
		}
		w := pipeline.NewShardedWriter(sink, schema, limit)
		r := &benchReader{schema: schema, recs: recs}
		var stages []pipeline.Transform
		if s := pipeline.NewTokenize(tok); s != nil {
			stages = append(stages, s)
		}
		var rows int64
		if overlap {
			rows, err = pipeline.Run(r, stages, w)
		} else {
			rows, err = pipeline.RunSerial(r, stages, w)
		}
		if err != nil {
			t.Fatalf("run(overlap=%v): %v", overlap, err)
		}
		return w.Shards(), rows
	}

	serial, serialRows := run(t.TempDir(), false)
	overlapped, overlappedRows := run(t.TempDir(), true)

	if serialRows != overlappedRows {
		t.Fatalf("rows differ: serial %d, overlapped %d", serialRows, overlappedRows)
	}
	if serialRows != benchRows*benchBatches {
		t.Fatalf("rows lost: got %d, want %d", serialRows, benchRows*benchBatches)
	}
	if len(serial) != len(overlapped) {
		t.Fatalf("shard count differs: serial %d, overlapped %d", len(serial), len(overlapped))
	}
	if len(serial) < 2 {
		t.Fatalf("only %d shard(s); the limit is not exercising the roll", len(serial))
	}
	for i := range serial {
		s, o := serial[i], overlapped[i]
		if s.SHA256 != o.SHA256 || s.Bytes != o.Bytes || s.Rows != o.Rows {
			t.Fatalf("shard %d differs:\n  serial     %d rows %d bytes %s\n  overlapped %d rows %d bytes %s",
				i, s.Rows, s.Bytes, s.SHA256, o.Rows, o.Bytes, o.SHA256)
		}
	}
}

// Each stage's failure has to survive the move off the straight line: the error
// still names the stage that refused, the run still stops, and the writer is
// still closed. Serial Run closes it on every path, and a half-written file
// nobody closed is worse than a failure.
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

type failTransform struct{ at, n int }

func (f *failTransform) Name() string { return "explode" }
func (f *failTransform) Apply(rec arrow.Record) (arrow.Record, error) {
	f.n++
	if f.n == f.at {
		return nil, errors.New("refused")
	}
	return rec, nil
}

// countingWriter fails on demand and counts its closes, because closing twice
// and closing never are both defects and neither shows up as a wrong answer.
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
