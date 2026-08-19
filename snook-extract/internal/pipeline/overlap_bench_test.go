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

	"github.com/XogtaTech/snook-extract/internal/manifest"
	"github.com/XogtaTech/snook-extract/internal/pipeline"
	tokstage "github.com/XogtaTech/snook-tokstage"
)

// What the three stages cost, and whether running them at once is worth
// anything.
//
// The read, the tokenize and the write are separate stages that today run one
// after another in a single goroutine, so while a batch is being enciphered
// nothing is being read and nothing is being written. Whether that idleness is
// worth removing depends entirely on how the time divides between the three,
// which nothing here has ever measured.
//
// The pipeline is assembled from the real parts — the real Tokenize stage over
// real FF1, and the real sharded Parquet writer onto a real filesystem — so
// that the proportions are the product's and not a model's. Only the source is
// synthetic, and it is the one stage whose real cost cannot be reproduced on
// this machine: a database read is mostly waiting on a socket. `-sourcedelay`
// puts that wait back.
//
// Every measurement reports CPU time beside wall clock. A wall-clock figure
// alone cannot distinguish a change that did more work at once from a machine
// that was busy with something else, and both turn up.

const (
	benchRows    = 10_000 // rows per batch
	benchBatches = 40     // batches per run
	benchCols    = 20     // columns, of which benchProtected are enciphered
)

var benchProtected = []string{"card_number", "ssn", "phone"}

// sourceDelay models a source that is waited on rather than computed. A JDBC
// read spends most of its time on a socket, and that is precisely the time a
// serial pipeline cannot use for anything else.
var sourceDelay = func() time.Duration {
	if v := os.Getenv("SNOOK_BENCH_SOURCE_DELAY"); v != "" {
		d, err := time.ParseDuration(v)
		if err == nil {
			return d
		}
	}
	return 0
}()

// benchReader hands out pre-built batches. Building them is deliberately not
// counted: a real reader's cost is its driver and its socket, and including a
// synthetic builder's cost would make the read stage look like whatever this
// file happens to do.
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

// buildBatches makes the records once, so every run of the pipeline reads the
// same bytes and the comparison is between pipelines rather than between two
// different piles of data.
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

// benchTokenizer is the real stage over real FF1: three enciphered columns and
// no vault, so nothing here waits on a network.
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
//
// Reporting it beside wall clock is what distinguishes a run that used more of
// the machine from a run that merely took longer — a distinction wall clock
// alone cannot make, and one that decides whether a result is a result.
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

// report prints wall, cpu and parallelism as one line, which is the form that
// makes a suspended or thermally throttled machine visible at a glance.
func report(b *testing.B, wall, cpu time.Duration, rows int64) {
	b.ReportMetric(float64(rows)/wall.Seconds(), "rows/s")
	b.ReportMetric(cpu.Seconds()/wall.Seconds(), "par")
	b.ReportMetric(cpu.Seconds(), "cpu-s")
}

func benchPipeline(b *testing.B, overlap bool) {
	schema, _, recs := buildBatches(b)
	tok := benchTokenizer(b)
	dir := b.TempDir()

	// One untimed run, so the first iteration does not also pay for the page
	// cache and the allocator warming up.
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
