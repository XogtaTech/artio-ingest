package pipeline

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// fakeSink fails on demand, in each of the three ways a destination can.
type fakeSink struct {
	failCreate map[int]bool
	failWrite  map[int]bool
	failClose  map[int]bool
	got        map[string][]byte
}

func newFakeSink() *fakeSink {
	return &fakeSink{failCreate: map[int]bool{}, failWrite: map[int]bool{},
		failClose: map[int]bool{}, got: map[string][]byte{}}
}

func (f *fakeSink) Create(n int) (io.WriteCloser, string, error) {
	name := shardName("part", n)
	if f.failCreate[n] {
		return nil, name, errors.New("connection refused")
	}
	return &fakeWriter{sink: f, name: name,
		failWrite: f.failWrite[n], failClose: f.failClose[n]}, name, nil
}

type fakeWriter struct {
	sink                 *fakeSink
	name                 string
	buf                  []byte
	failWrite, failClose bool
}

func (w *fakeWriter) Write(p []byte) (int, error) {
	if w.failWrite {
		return 0, errors.New("broken pipe")
	}
	w.buf = append(w.buf, p...)
	return len(p), nil
}

func (w *fakeWriter) Close() error {
	if w.failClose {
		return errors.New("access denied")
	}
	w.sink.got[w.name] = w.buf
	return nil
}

func write(t *testing.T, s Sink, n int, data string) {
	t.Helper()
	w, _, err := s.Create(n)
	if err != nil {
		t.Fatalf("create %d: %v", n, err)
	}
	if _, err := io.WriteString(w, data); err != nil {
		t.Fatalf("write %d: %v", n, err)
	}
	if err := w.Close(); err != nil {
		t.Fatalf("close %d: %v", n, err)
	}
}

// A shard that arrives leaves nothing behind. Otherwise every successful run
// would quietly accumulate a second copy of the extract on the source host.
func TestSpillRemovesLocalCopyOnSuccess(t *testing.T) {
	dir := t.TempDir()
	inner := newFakeSink()
	s, err := NewSpillSink(inner, dir, "part")
	if err != nil {
		t.Fatal(err)
	}
	write(t, s, 0, "hello")

	if len(s.Pending()) != 0 {
		t.Errorf("nothing failed, so nothing should be pending: %+v", s.Pending())
	}
	if got := string(inner.got["part.parquet"]); got != "hello" {
		t.Errorf("destination got %q, want %q", got, "hello")
	}
	left, _ := filepath.Glob(filepath.Join(dir, "*"))
	if len(left) != 0 {
		t.Errorf("local copy should be gone, found %v", left)
	}
}

// The point of the whole mechanism: bytes that could not be delivered are still
// on disk afterwards, and are reported rather than silently kept.
func TestSpillKeepsLocalCopyOnFailure(t *testing.T) {
	for _, tc := range []struct {
		name   string
		arm    func(*fakeSink)
		reason string
	}{
		{"destination unreachable", func(f *fakeSink) { f.failCreate[0] = true }, "connection refused"},
		{"fails partway through", func(f *fakeSink) { f.failWrite[0] = true }, "broken pipe"},
		{"fails on upload completion", func(f *fakeSink) { f.failClose[0] = true }, "access denied"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			inner := newFakeSink()
			tc.arm(inner)
			s, err := NewSpillSink(inner, dir, "part")
			if err != nil {
				t.Fatal(err)
			}
			// Close must not report an error: the run has to keep reading the
			// source, which is the thing that cannot be repeated.
			write(t, s, 0, "irreplaceable")

			pending := s.Pending()
			if len(pending) != 1 {
				t.Fatalf("want 1 pending shard, got %d", len(pending))
			}
			if !strings.Contains(pending[0].Reason, tc.reason) {
				t.Errorf("reason %q should mention %q", pending[0].Reason, tc.reason)
			}
			if pending[0].N != 0 {
				t.Errorf("shard index recorded as %d, want 0", pending[0].N)
			}
			body, err := os.ReadFile(pending[0].Local)
			if err != nil {
				t.Fatalf("the held copy is the whole point and it is not there: %v", err)
			}
			if string(body) != "irreplaceable" {
				t.Errorf("held copy is %q, want %q", body, "irreplaceable")
			}
			if int64(len(body)) != pending[0].Bytes {
				t.Errorf("recorded %d bytes, file has %d", pending[0].Bytes, len(body))
			}
		})
	}
}

// A destination that breaks partway leaves the shards before it delivered and
// the shards after it held, and the two lists must not overlap.
func TestSpillSeparatesDeliveredFromHeld(t *testing.T) {
	dir := t.TempDir()
	inner := newFakeSink()
	inner.failClose[1] = true
	inner.failCreate[2] = true
	s, err := NewSpillSink(inner, dir, "part")
	if err != nil {
		t.Fatal(err)
	}
	for n, data := range []string{"one", "two", "three"} {
		write(t, s, n, data)
	}

	pending := s.Pending()
	if len(pending) != 2 {
		t.Fatalf("want 2 held, got %d: %+v", len(pending), pending)
	}
	held := map[int]bool{}
	for _, p := range pending {
		held[p.N] = true
	}
	if !held[1] || !held[2] {
		t.Errorf("shards 1 and 2 should be held, got %v", held)
	}
	if _, ok := inner.got["part.parquet"]; !ok {
		t.Error("shard 0 succeeded and should be at the destination")
	}
	if _, ok := inner.got["part-00001.parquet"]; ok {
		t.Error("shard 1 failed to close; it must not count as delivered")
	}
}
