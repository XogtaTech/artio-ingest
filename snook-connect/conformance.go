package connect

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
)

// TB is the part of *testing.T this suite uses.
//
// An interface rather than *testing.T, and the reason is the suite itself. A
// conformance suite that cannot be tested is a suite nobody knows the
// strength of — it would pass a broken connector silently and look like
// review while doing none. testing.T is a concrete struct with unexported
// state, so taking it directly makes the suite unobservable; taking this
// makes it possible to hand Verify a recorder and assert that a deliberately
// broken connector fails.
//
// *testing.T satisfies it as-is, so a connector author writes the obvious
// thing and never sees this type.
//
// Fatalf must abort the caller. testing.T does that with runtime.Goexit; a
// substitute should panic. Either way Verify treats it as "this check is
// over".
type TB interface {
	Helper()
	Errorf(format string, args ...any)
	Fatalf(format string, args ...any)
	Fatal(args ...any)
}

// Fixture is one case the suite runs: a source the connector can open, and
// the rows it must produce.
type Fixture struct {
	// Name appears in the failure message.
	Name string

	// Config opens the fixture. The connector's own test supplies whatever
	// it needs — a temp file it wrote, a container it started.
	Config Config

	// Want is the rows, in order. Absent fields are marked in Present; an
	// empty Present means every field is present, which is the common case.
	Want []Row
}

// Row is one expected row.
type Row struct {
	Values  []string
	Present []bool
}

// Verify runs the conformance suite against a connector.
//
// A connector reads customer data with the platform's credentials, inside the
// platform's process. "It worked when I tried it" is not the standard — the
// standard is that it behaves the way every other connector behaves in the
// cases nobody demonstrates: an empty source, a cancelled context, a double
// Close, a row whose field is absent rather than empty.
//
// The suite asserts the contract, not the data. It does not know what a
// Parquet file should contain; it knows that whatever a source returns has to
// have the same width as its columns, that absence and emptiness are
// different, and that io.EOF means what it says.
//
// Call it from the connector's own test:
//
//	func TestConformance(t *testing.T) {
//	    connect.Verify(t, myOpener, myFixtures(t))
//	}
func Verify(t TB, open Opener, fixtures []Fixture) {
	t.Helper()
	if len(fixtures) == 0 {
		t.Fatal("connect: Verify needs at least one fixture; a suite with " +
			"nothing to run passes and proves nothing")
	}
	for _, f := range fixtures {
		verifyRows(t, open, f)
		verifyColumnsAreStable(t, open, f)
		verifyEOFIsSticky(t, open, f)
		verifyCloseTwice(t, open, f)
		verifyCloseAfterEOF(t, open, f)
	}
	verifyCancellation(t, open, fixtures[0])
}

// drainLimit bounds every loop that reads to exhaustion.
//
// Found by the suite's own test: a connector that never returns EOF made
// verifyEOFIsSticky loop forever, so the failure mode of a broken connector
// was a hung test rather than a message. A suite that can hang is a suite
// somebody eventually runs with a timeout and stops reading.
const drainLimit = 100_000

func mustOpen(t TB, open Opener, f Fixture) Source {
	t.Helper()
	src, err := open(context.Background(), f.Config)
	if err != nil {
		t.Fatalf("opening %s: %v", f.Name, err)
	}

	return src
}

// The rows are what the fixture said, and every one is the right width.
func verifyRows(t TB, open Opener, f Fixture) {
	src := mustOpen(t, open, f)
	defer src.Close()
	cols := src.Columns()

	for i := 0; ; i++ {
		values, present, err := src.Next()
		if errors.Is(err, EOF) {
			if i != len(f.Want) {
				t.Errorf("%s: source ended after %d rows, fixture expects %d", f.Name, i, len(f.Want))
			}
			return
		}
		if err != nil {
			t.Fatalf("row %d: %v", i, err)
		}
		if i >= len(f.Want) {
			t.Errorf("%s: source produced more than the %d rows the fixture "+
				"expects", f.Name, len(f.Want))

			return // reported, not fatal: the later checks still have something to say
		}
		// The width rule. A short row is the bug that turns into a column
		// shifted by one, which is silent and survives every eyeball.
		if len(values) != len(cols) || len(present) != len(cols) {
			t.Fatalf("row %d has %d values and %d present flags for %d columns; "+
				"all three must match or a downstream column reads its neighbour's data",
				i, len(values), len(present), len(cols))
		}
		want := f.Want[i]
		if strings.Join(values, "\x1f") != strings.Join(want.Values, "\x1f") {
			t.Errorf("%s: row %d: got %q, want %q", f.Name, i, values, want.Values)
		}
		if len(want.Present) > 0 {
			for j := range want.Present {
				if j < len(present) && present[j] != want.Present[j] {
					t.Errorf("row %d column %q: present=%v, want %v — absence and "+
						"emptiness are different and the platform relies on the "+
						"difference", i, cols[j], present[j], want.Present[j])
				}
			}
		}
	}
}

// Columns is answered before the first row and does not change after it.
//
// A source that discovers a new field half way through and widens itself
// leaves every row already written one column short.
func verifyColumnsAreStable(t TB, open Opener, f Fixture) {
	src := mustOpen(t, open, f)
	defer src.Close()

	before := append([]string(nil), src.Columns()...)
	if _, _, err := src.Next(); err != nil && !errors.Is(err, EOF) {
		t.Fatalf("first row: %v", err)
	}
	after := src.Columns()

	if strings.Join(before, "\x1f") != strings.Join(after, "\x1f") {
		t.Errorf("Columns changed after the first row: %v then %v. Report the "+
			"union up front and use the present slice for what a row lacks",
			before, after)
	}
}

// Once a source says EOF it keeps saying EOF.
//
// The platform's retry paths call Next again after an error, and a source
// that answers a row after EOF makes a run produce data that depends on how
// many times it was asked.
func verifyEOFIsSticky(t TB, open Opener, f Fixture) {
	src := mustOpen(t, open, f)
	defer src.Close()

	drained := false
	for i := 0; i < drainLimit; i++ {
		if _, _, err := src.Next(); err != nil {
			if !errors.Is(err, EOF) {
				t.Fatalf("draining: %v", err)
			}
			drained = true
			break
		}
	}
	if !drained {
		t.Errorf("source produced %d rows without reaching EOF; a source that "+
			"never ends makes a run that never finishes", drainLimit)

		return
	}
	for i := 0; i < 3; i++ {
		if _, _, err := src.Next(); !errors.Is(err, EOF) {
			t.Fatalf("Next returned %v after EOF; EOF must be final", err)
		}
	}
}

// Close twice is not an error.
//
// The platform closes on the error path and on the happy one, and they
// overlap: a source that panics or errors on the second call turns a handled
// failure into an unhandled one.
func verifyCloseTwice(t TB, open Opener, f Fixture) {
	src := mustOpen(t, open, f)

	if err := src.Close(); err != nil {
		t.Fatalf("first Close: %v", err)
	}
	if err := src.Close(); err != nil {
		t.Errorf("second Close returned %v; Close must be safe to call twice", err)
	}
}

func verifyCloseAfterEOF(t TB, open Opener, f Fixture) {
	src := mustOpen(t, open, f)
	for i := 0; i < drainLimit; i++ {
		if _, _, err := src.Next(); err != nil {
			break
		}
	}
	if err := src.Close(); err != nil {
		t.Errorf("Close after EOF returned %v", err)
	}
}

// Opening honours the context.
//
// A connector that ignores it makes a run uncancellable: the operator asks
// for a stop, the scheduler asks for a stop, and the process sits in a dial
// nobody can interrupt.
func verifyCancellation(t TB, open Opener, f Fixture) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	done := make(chan error, 1)
	go func() {
		src, err := open(ctx, f.Config)
		if src != nil {
			src.Close()
		}
		done <- err
	}()

	select {
	case <-done:
		// Either answer is acceptable. A local file opens faster than the
		// cancellation can be noticed and there is nothing wrong with that;
		// what matters is that it returned rather than hanging.
	case <-time.After(5 * time.Second):
		t.Fatal("Open did not return within 5s on a cancelled context; a " +
			"connector that ignores cancellation makes a run impossible to stop")
	}
}

// Describe renders what a build can read, for an error or an operator.
func Describe() string {
	mu.RLock()
	defer mu.RUnlock()
	var b strings.Builder
	for _, k := range kindsLocked() {
		fmt.Fprintf(&b, "  %-12s %s\n", k, registered[k].Describe)
	}

	return b.String()
}
