package pipeline_test

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	tokstage "github.com/xogtatech/artio-ingest/artio-tokstage"
)

// What the three stages cost, and whether running them at once is worth
// anything. Real cipher, real Parquet writer; only the source is synthetic,
// since a database read is mostly waiting on a socket.
//
// CPU time is reported beside wall clock: wall alone cannot tell a change that
// used more of the machine from a machine that was busy with something else.

const (
	benchRows    = 10_000 // rows per batch
	benchBatches = 40     // batches per run
	benchCols    = 20     // columns, of which benchProtected are enciphered
)

var benchProtected = []string{"card_number", "ssn", "phone"}

// A source that is waited on rather than computed — the time a serial pipeline
// cannot use for anything else.
var sourceDelay = func() time.Duration {
	if v := os.Getenv("ARTIO_BENCH_SOURCE_DELAY"); v != "" {
		d, err := time.ParseDuration(v)
		if err == nil {
			return d
		}
	}
	return 0
}()

// Pre-built batches: a real reader's cost is its driver and socket, not a
// synthetic builder.
type benchReader struct {
	schema *arrow.Schema
	fields []manifest.Field
	recs   []arrow.Record
	n      int
	delay  time.Duration
}

func (r *benchReader) Schema() *arrow.Schema    { return r.schema }
func (r *benchReader) Fields() []manifest.Field { return r.fields }
func (r *benchReader) Close() error             { return nil }

func (r *benchReader) Next() (arrow.Record, error) {
	if r.n >= len(r.recs) {
		return nil, io.EOF
	}
	if r.delay > 0 {
		time.Sleep(r.delay)
	}
	rec := r.recs[r.n]
	r.n++
	return rec, nil
}

// Built once, so the comparison is between pipelines, not between two piles of
// data.
func buildBatches(tb testing.TB) (*arrow.Schema, []manifest.Field, []arrow.Record) {
	tb.Helper()
	alloc := memory.NewGoAllocator()

	fields := make([]arrow.Field, 0, benchCols)
	mfields := make([]manifest.Field, 0, benchCols)
	for _, name := range benchProtected {
		fields = append(fields, arrow.Field{Name: name, Type: arrow.BinaryTypes.String, Nullable: true})
		mfields = append(mfields, manifest.Field{Name: name, Type: "varchar", Nullable: true})
	}
	for i := len(benchProtected); i < benchCols; i++ {
		var typ arrow.DataType
		var desc string
		switch i % 3 {
		case 0:
			typ, desc = arrow.PrimitiveTypes.Int64, "bigint"
		case 1:
			typ, desc = arrow.PrimitiveTypes.Float64, "double"
		default:
			typ, desc = arrow.BinaryTypes.String, "varchar"
		}
		name := fmt.Sprintf("col_%02d", i)
		fields = append(fields, arrow.Field{Name: name, Type: typ, Nullable: true})
		mfields = append(mfields, manifest.Field{Name: name, Type: desc, Nullable: true})
	}
	schema := arrow.NewSchema(fields, nil)

	recs := make([]arrow.Record, 0, benchBatches)
	for b := 0; b < benchBatches; b++ {
		rb := array.NewRecordBuilder(alloc, schema)
		for c, f := range schema.Fields() {
			switch bld := rb.Field(c).(type) {
			case *array.StringBuilder:
				for r := 0; r < benchRows; r++ {
					seq := b*benchRows + r
					switch f.Name {
					case "card_number":
						bld.Append(fmt.Sprintf("%016d", 4111111111110000+int64(seq)))
					case "ssn":
						bld.Append(fmt.Sprintf("%09d", 100000000+seq%800000000))
					case "phone":
						bld.Append(fmt.Sprintf("%010d", 2125550000+seq%9000000))
					default:
						// A tenth null, so the null path is exercised on the
						// columns that are merely copied as well as on the
						// ones that are enciphered.
						if seq%10 == 0 {
							bld.AppendNull()
						} else {
							bld.Append(fmt.Sprintf("value-%d-%d", c, seq))
						}
					}
				}
			case *array.Int64Builder:
				for r := 0; r < benchRows; r++ {
					bld.Append(int64(b*benchRows + r))
				}
			case *array.Float64Builder:
				for r := 0; r < benchRows; r++ {
					bld.Append(float64(b*benchRows+r) * 1.5)
				}
			}
		}
		recs = append(recs, rb.NewRecord())
		rb.Release()
	}
	return schema, mfields, recs
}

// Real FF1 over three columns, no vault, so nothing waits on a network.
func benchTokenizer(tb testing.TB) pipeline.Tokenizer {
	tb.Helper()
	cols := []tokstage.Column{
		{Name: "card_number", Class: "pci", Mode: tokstage.ModeFPE, TweakScope: "column"},
		{Name: "ssn", Class: "pii", Mode: tokstage.ModeFPE, TweakScope: "column"},
		{Name: "phone", Class: "pii", Mode: tokstage.ModeFPE, TweakScope: "column"},
	}
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i * 7)
	}
	stage, err := tokstage.New(tokstage.Options{
		Dataset: "bench", Columns: cols, Key: key,
	})
	if err != nil {
		tb.Fatalf("tokstage: %v", err)
	}
	return stage
}

// rusage returns CPU time charged to this process, user plus system.
func rusage() time.Duration {
	var ru syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &ru); err != nil {
		return 0
	}
	tv := func(t syscall.Timeval) time.Duration {
		return time.Duration(t.Sec)*time.Second + time.Duration(t.Usec)*time.Microsecond
	}
	return tv(ru.Utime) + tv(ru.Stime)
}

// runOnce drives one whole extract and returns the rows written.
func runOnce(tb testing.TB, recs []arrow.Record, schema *arrow.Schema, tok pipeline.Tokenizer, dir string, overlap bool) int64 {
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

	var rows int64
	if overlap {
		rows, err = pipeline.Run(r, stages, w)
	} else {
		rows, err = pipeline.RunSerial(r, stages, w)
	}
	if err != nil {
		tb.Fatalf("run: %v", err)
	}
	return rows
}

// wall, cpu and parallelism in one line: a throttled machine is visible at a
// glance.
func report(b *testing.B, wall, cpu time.Duration, rows int64) {
	b.ReportMetric(float64(rows)/wall.Seconds(), "rows/s")
	b.ReportMetric(cpu.Seconds()/wall.Seconds(), "par")
	b.ReportMetric(cpu.Seconds(), "cpu-s")
}

func benchPipeline(b *testing.B, overlap bool) {
	schema, _, recs := buildBatches(b)
	tok := benchTokenizer(b)
	dir := b.TempDir()

	// Untimed warm-up: page cache and allocator.
	_ = runOnce(b, recs, schema, tok, filepath.Join(dir, "warm"), overlap)

	var rows int64
	b.ResetTimer()
	cpu0 := rusage()
	wall0 := time.Now()
	for i := 0; i < b.N; i++ {
		rows += runOnce(b, recs, schema, tok, filepath.Join(dir, fmt.Sprintf("r%d", i)), overlap)
	}
	wall := time.Since(wall0)
	cpu := rusage() - cpu0
	b.StopTimer()

	report(b, wall, cpu, rows)
}

func BenchmarkPipelineSerial(b *testing.B)     { benchPipeline(b, false) }
func BenchmarkPipelineOverlapped(b *testing.B) { benchPipeline(b, true) }
