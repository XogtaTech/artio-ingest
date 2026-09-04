package pipeline

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func mirrorDirs(t *testing.T, n int) []string {
	t.Helper()
	root := t.TempDir()
	outs := make([]string, n)
	for i := range outs {
		d := filepath.Join(root, "loc", string(rune('a'+i)))
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
		// The primary names the file; a mirror is a location, and the copy
		// under it carries the primary's shard name.
		if i == 0 {
			outs[i] = filepath.Join(d, "part.parquet")
		} else {
			outs[i] = d
		}
	}
	return outs
}

// copyAt is where a mirror holds the primary's shard.
func copyAt(out, primaryShard string, i int) string {
	if i == 0 {
		return primaryShard
	}
	return filepath.Join(out, filepath.Base(primaryShard))
}

// The point of writing at once rather than running the extract twice: every
// location holds the same bytes, because they came from one read.
func TestEveryLocationGetsTheSameBytes(t *testing.T) {
	outs := mirrorDirs(t, 3)
	sink, _, err := NewMirrorSink(outs)
	if err != nil {
		t.Fatal(err)
	}
	w, name, err := sink.Create(0)
	if err != nil {
		t.Fatal(err)
	}
	if name == "" {
		t.Fatal("no shard name from the primary")
	}
	payload := []byte("PAR1 and then some bytes that stand in for a shard")
	if n, err := w.Write(payload); err != nil || n != len(payload) {
		t.Fatalf("write returned %d, %v", n, err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	for i, out := range outs {
		at := copyAt(out, name, i)
		got, err := os.ReadFile(at)
		if err != nil {
			t.Fatalf("%s: %v", at, err)
		}
		if string(got) != string(payload) {
			t.Errorf("%s holds %q, want %q", at, got, payload)
		}
	}
}

// A mirror that quietly did not receive the bytes is believed to exist until
// the day it is needed, so one failure fails the shard and names which.
func TestAFailedLocationFailsTheShard(t *testing.T) {
	outs := mirrorDirs(t, 2)
	// The second location is a file where a directory has to be, so creating
	// the shard under it cannot work.
	blocked := filepath.Join(t.TempDir(), "not-a-dir")
	if err := os.WriteFile(blocked, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	outs[1] = filepath.Join(blocked, "sub", "part.parquet")

	sink, _, err := NewMirrorSink(outs)
	if err == nil {
		_, _, err = sink.Create(0)
	}
	if err == nil {
		t.Fatal("a destination that cannot be written was accepted")
	}
	if !strings.Contains(err.Error(), blocked) {
		t.Fatalf("error does not name the location that failed: %v", err)
	}
}

// Two writers racing for one object, with the run reporting a copy it does not
// have.
func TestTheSameLocationTwiceIsRefused(t *testing.T) {
	outs := mirrorDirs(t, 1)
	_, _, err := NewMirrorSink([]string{outs[0], outs[0]})
	if err == nil {
		t.Fatal("the same destination was accepted twice")
	}
	if !strings.Contains(err.Error(), "twice") {
		t.Fatalf("refusal does not say why: %v", err)
	}
}

// One destination must behave exactly as it did before this existed.
func TestASingleDestinationIsUnchanged(t *testing.T) {
	outs := mirrorDirs(t, 1)
	sink, base, err := NewMirrorSink(outs)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := sink.(*MirrorSink); ok {
		t.Fatal("a single destination was wrapped in a mirror")
	}
	if base == "" {
		t.Fatal("no base name")
	}
}
