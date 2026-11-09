package kafkaread

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync/atomic"
	"testing"

	"github.com/apache/arrow-go/v18/arrow/array"
)

// fakeBroker serves fixed partitions through the same fetcher seam the Conn
// implementation uses, so the parallel reader runs without a live broker.
type fakeBroker struct {
	perFetch int
	failPart int // partition whose fetch fails; -1 for none
	open     atomic.Int64
}

type fakeFetcher struct {
	b          *fakeBroker
	part       int
	next, last int64
}

func (fb *fakeBroker) opener() opener {
	return func(_ context.Context, part int, first, last int64) (fetcher, error) {
		fb.open.Add(1)
		return &fakeFetcher{b: fb, part: part, next: first, last: last}, nil
	}
}

func (f *fakeFetcher) Fetch(ctx context.Context) ([]message, error) {
	if f.part == f.b.failPart {
		return nil, errors.New("boom")
	}
	if f.next >= f.last {
		return nil, io.EOF
	}
	var out []message
	for len(out) < f.b.perFetch && f.next < f.last {
		out = append(out, message{Offset: f.next,
			Value: []byte(fmt.Sprintf(`{"p":%d,"o":%d,"pad":"x"}`, f.part, f.next))})
		f.next++
	}
	return out, nil
}
func (f *fakeFetcher) Close() error { return nil }

func drain(t *testing.T, r *Reader) (map[[2]int64]int, map[int64]int64, error) {
	t.Helper()
	seen := map[[2]int64]int{}
	lastOff := map[int64]int64{} // partition -> last offset seen, to check order
	for {
		rec, err := r.Next()
		if err == io.EOF {
			return seen, lastOff, nil
		}
		if err != nil {
			return seen, lastOff, err
		}
		pc := rec.Column(0).(*array.String)
		oc := rec.Column(1).(*array.String)
		for i := 0; i < int(rec.NumRows()); i++ {
			var p, o int64
			fmt.Sscan(pc.Value(i), &p)
			fmt.Sscan(oc.Value(i), &o)
			seen[[2]int64{p, o}]++
			if prev, ok := lastOff[p]; ok && o != prev+1 {
				t.Errorf("partition %d out of order: %d after %d", p, o, prev)
			}
			lastOff[p] = o
		}
		rec.Release()
	}
}

func TestParallelReadsEveryMessageOnce(t *testing.T) {
	bounds := []Bound{}
	want := 0
	for p := 0; p < 16; p++ {
		first := int64(p * 3) // a resumed window starts mid-partition
		last := first + int64(500+p*37)
		bounds = append(bounds, Bound{Partition: p, First: first, Last: last})
		want += int(last - first)
	}
	bounds = append(bounds, Bound{Partition: 16, First: 9, Last: 9}) // nothing new
	for _, readers := range []int{0, 1, 4} {
		t.Run(fmt.Sprintf("readers=%d", readers), func(t *testing.T) {
			fb := &fakeBroker{perFetch: 700, failPart: -1}
			r := newReader(Config{Columns: []string{"p", "o"}, BatchSize: 128, PartitionReaders: readers},
				bounds, fb.opener())
			defer r.Close()
			seen, lastOff, err := drain(t, r)
			if err != nil {
				t.Fatal(err)
			}
			if len(seen) != want {
				t.Fatalf("got %d distinct messages, want %d", len(seen), want)
			}
			for k, n := range seen {
				if n != 1 {
					t.Fatalf("message %v read %d times", k, n)
				}
			}
			for _, b := range bounds {
				if b.First >= b.Last {
					continue
				}
				if lastOff[int64(b.Partition)] != b.Last-1 {
					t.Errorf("partition %d ended at %d, want %d", b.Partition, lastOff[int64(b.Partition)], b.Last-1)
				}
			}
			if got := r.Bounds(); len(got) != len(bounds) || got[3] != bounds[3] {
				t.Errorf("bounds changed: %v", got)
			}
			if fb.open.Load() != 16 {
				t.Errorf("opened %d partitions, want 16", fb.open.Load())
			}
		})
	}
}

func TestParallelMaxMessagesIsFirstWindowPrefix(t *testing.T) {
	bounds := []Bound{{0, 0, 300}, {1, 0, 300}}
	fb := &fakeBroker{perFetch: 100, failPart: -1}
	r := newReader(Config{Columns: []string{"p", "o"}, BatchSize: 64, MaxMessages: 350}, bounds, fb.opener())
	defer r.Close()
	seen, _, err := drain(t, r)
	if err != nil {
		t.Fatal(err)
	}
	if len(seen) != 350 {
		t.Fatalf("got %d messages, want 350", len(seen))
	}
	for o := int64(0); o < 300; o++ {
		if seen[[2]int64{0, o}] != 1 {
			t.Fatalf("partition 0 offset %d missing", o)
		}
	}
}

func TestParallelErrorSurfaces(t *testing.T) {
	bounds := []Bound{{0, 0, 100}, {1, 0, 100}, {2, 0, 100}}
	fb := &fakeBroker{perFetch: 10, failPart: 1}
	r := newReader(Config{Columns: []string{"p", "o"}, BatchSize: 10}, bounds, fb.opener())
	if _, _, err := drain(t, r); err == nil {
		t.Fatal("expected the partition 1 error")
	}
	r.Close()
}

func TestParallelDroppedAndBadMessage(t *testing.T) {
	r := newReader(Config{Columns: []string{"p"}, BatchSize: 50}, []Bound{{0, 0, 200}}, (&fakeBroker{perFetch: 200, failPart: -1}).opener())
	defer r.Close()
	for {
		rec, err := r.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		rec.Release()
	}
	if r.Dropped["o"] != 200 || r.Dropped["pad"] != 200 {
		t.Fatalf("dropped %v", r.Dropped)
	}
}
