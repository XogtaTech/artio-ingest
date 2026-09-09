package ingest

import (
	"bytes"
	"context"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/compute"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// What the streaming rewrite is worth, measured as peak heap rather than as
// total allocation.
//
// `-benchmem` reports bytes allocated over the whole run, which a streaming
// implementation racks up just as happily as a buffering one — it allocates a
// batch, releases it, allocates the next. The claim is about how much is
// resident at once, so that is what is sampled here.

// peakHeap runs fn while sampling HeapInuse, and returns the high-water mark.
func peakHeap(fn func()) uint64 {
	runtime.GC()
	var peak atomic.Uint64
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
				cur := peak.Load()
				if ms.HeapInuse <= cur || peak.CompareAndSwap(cur, ms.HeapInuse) {
					break
				}
			}
			time.Sleep(time.Millisecond)
		}
	}()
	fn()
	close(stop)
	<-done
	return peak.Load()
}

// rewriteWholeFile is the implementation this replaced: read the entire file
// into an Arrow table, build a key string per row, filter into a second full
// table, write that. Kept here only so the comparison is against something
// real rather than an estimate.
func rewriteWholeFile(ctx context.Context, data []byte, ks *KeySet) ([]byte, error) {
	tbl, err := readParquet(data)
	if err != nil {
		return nil, err
	}
	defer tbl.Release()

	n := int(tbl.NumRows())
	keyVals := make([][]string, len(ks.KeyCols))
	for i, name := range ks.KeyCols {
		idx := tbl.Schema().FieldIndices(name)
		v, err := columnStrings(tbl.Column(idx[0]), n)
		if err != nil {
			return nil, err
		}
		keyVals[i] = v
	}

	mem := memory.NewGoAllocator()
	mb := array.NewBooleanBuilder(mem)
	defer mb.Release()
	parts := make([]string, len(ks.KeyCols))
	for r := 0; r < n; r++ {
		for i := range ks.KeyCols {
			parts[i] = keyVals[i][r]
		}
		_, hit := ks.Keys[strings.Join(parts, keySep)]
		mb.Append(!hit)
	}
	mask := mb.NewBooleanArray()
	defer mask.Release()

	filtered, err := compute.FilterTable(ctx, tbl, compute.NewDatumWithoutOwning(mask),
		compute.DefaultFilterOptions())
	if err != nil {
		return nil, err
	}
	defer filtered.Release()

	var buf bytes.Buffer
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(tbl.Schema(), &buf, props, pqarrow.DefaultWriterProps())
	if err != nil {
		return nil, err
	}
	if err := fw.WriteTable(filtered, 64*1024); err != nil {
		_ = fw.Close()
		return nil, err
	}
	if err := fw.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func TestStreamingRewriteHoldsLessThanTheWholeFile(t *testing.T) {
	if testing.Short() {
		t.Skip("allocates a few hundred MB")
	}
	if raceEnabled {
		// Measured under -race this test is a coin toss: three runs in a row
		// gave 83%, 103% and 106% where an uninstrumented build gives 68-76%
		// every time. The detector allocates shadow state in proportion to
		// allocation traffic, the whole-file rewrite and the streaming one
		// differ in traffic by design, and that difference lands on top of
		// the difference being measured — 5.4MB of Parquet against a ~100MB
		// backdrop that is mostly the detector.
		//
		// So it is skipped rather than loosened. A memory assertion with a
		// margin wide enough to survive the race detector would no longer
		// fail if streaming started holding the whole file, which is the only
		// thing it is here to catch. snook's ci/check.sh runs it separately
		// without -race, so the guarantee stays gated.
		t.Skip("heap measurement under the race detector measures the detector; " +
			"run without -race")
	}
	// Row groups of 50k rows, which is the shape a real Iceberg file has.
	// Written as one row group the comparison is meaningless: a Parquet reader
	// cannot hand out less than a row group, so both implementations decode the
	// whole thing and the streaming one has nothing to stream.
	const rows = 400_000
	data := buildParquetRowGroups(t, 1, rows, 50_000)
	ks := keySet([]string{"id"}, "5", "200000", "399999")
	ctx := context.Background()

	whole := peakHeap(func() {
		if _, err := rewriteWholeFile(ctx, data, ks); err != nil {
			t.Fatalf("whole-file: %v", err)
		}
	})
	streamed := peakHeap(func() {
		if _, _, _, err := RewriteDrop(ctx, data, ks); err != nil {
			t.Fatalf("streaming: %v", err)
		}
	})

	t.Logf("parquet on disk: %.1f MB", float64(len(data))/1e6)
	t.Logf("peak heap, whole-file: %.1f MB", float64(whole)/1e6)
	t.Logf("peak heap, streaming:  %.1f MB", float64(streamed)/1e6)
	if whole > 0 {
		t.Logf("streaming holds %.0f%% of what the whole-file rewrite held",
			float64(streamed)/float64(whole)*100)
	}

	// Deliberately loose. The point is that the working set stopped scaling
	// with the file; an exact ratio would be a GC-timing assertion pretending
	// to be a memory one.
	if streamed >= whole {
		t.Errorf("streaming peak %d is not below whole-file peak %d", streamed, whole)
	}
}
