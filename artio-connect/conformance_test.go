package connect_test

import (
	"context"
	"strings"
	"testing"

	"github.com/XogtaTech/artio-connect"
)

// recorder stands in for *testing.T so the suite's own strength can be
// measured. Fatalf panics with a sentinel, matching testing.T's abort.
type recorder struct {
	failed bool
	msgs   []string
}

type abort struct{}

func (r *recorder) Helper() {}
func (r *recorder) Errorf(format string, args ...any) {
	r.failed = true
	r.msgs = append(r.msgs, format)
}
func (r *recorder) Fatalf(format string, args ...any) {
	r.failed = true
	r.msgs = append(r.msgs, format)
	panic(abort{})
}
func (r *recorder) Fatal(args ...any) {
	r.failed = true
	panic(abort{})
}

func (r *recorder) run(f func()) {
	defer func() {
		if p := recover(); p != nil {
			if _, ok := p.(abort); !ok {
				panic(p)
			}
		}
	}()
	f()
}

// A connector broken in exactly one realistic way.
type broken struct {
	cols     []string
	rows     [][]string
	at       int
	widen    bool
	afterEOF bool
	short    bool
	noAbsent bool
	failTwo  bool
	closes   int
}

func (b *broken) Columns() []string {
	if b.widen && b.at > 0 {
		return append(append([]string(nil), b.cols...), "surprise")
	}

	return b.cols
}

func (b *broken) Next() ([]string, []bool, error) {
	if b.at >= len(b.rows) {
		if !b.afterEOF {
			return nil, nil, connect.EOF
		}
		b.at = 0
	}
	row := b.rows[b.at]
	b.at++
	values := append([]string(nil), row...)
	present := make([]bool, len(values))
	for i := range present {
		present[i] = b.noAbsent || values[i] != ""
	}
	if b.short && b.at == 2 {
		values, present = values[:len(values)-1], present[:len(present)-1]
	}

	return values, present, nil
}

func (b *broken) Close() error {
	b.closes++
	if b.failTwo && b.closes > 1 {
		return context.Canceled
	}

	return nil
}

func opener(proto broken) connect.Opener {
	return func(ctx context.Context, cfg connect.Config) (connect.Source, error) {
		cp := proto

		return &cp, nil
	}
}

func twoRows() []connect.Fixture {
	return []connect.Fixture{{
		Name:   "two rows",
		Config: connect.Config{Kind: "broken"},
		Want: []connect.Row{
			{Values: []string{"1", "London"}, Present: []bool{true, true}},
			{Values: []string{"2", ""}, Present: []bool{true, false}},
		},
	}}
}

var rows = [][]string{{"1", "London"}, {"2", ""}}

// The suite has to catch a connector broken the way a competent person breaks
// one. None of these are strawmen: collapsing absence into emptiness is what
// any reasonable reader does until somebody explains why not; rows after EOF
// are what a naive retry produces; a short row is the first malformed line.
//
// Without this test the suite could pass everything and still look like
// review, which is worse than having no suite at all.
func TestTheSuiteCatchesABrokenConnector(t *testing.T) {
	for _, tc := range []struct {
		name string
		src  broken
		want string
	}{
		{"columns widen mid-stream",
			broken{cols: []string{"id", "city"}, rows: rows, widen: true}, "Columns changed"},
		{"rows keep coming after EOF",
			broken{cols: []string{"id", "city"}, rows: rows, afterEOF: true}, "never ends"},
		{"a short row",
			broken{cols: []string{"id", "city"}, rows: rows, short: true}, "must match"},
		{"absence collapsed into emptiness",
			broken{cols: []string{"id", "city"}, rows: rows, noAbsent: true}, "absence and"},
		{"Close fails the second time",
			broken{cols: []string{"id", "city"}, rows: rows, failTwo: true}, "twice"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := &recorder{}
			r.run(func() { connect.Verify(r, opener(tc.src), twoRows()) })

			if !r.failed {
				t.Fatalf("the suite passed a connector whose %s", tc.name)
			}
			if !strings.Contains(strings.Join(r.msgs, "\n"), tc.want) {
				t.Errorf("caught it, but not for the stated reason: wanted %q in %v",
					tc.want, r.msgs)
			}
		})
	}
}

// And the other half: a correct connector passes, or the suite is just a way
// of refusing everything.
func TestTheSuitePassesACorrectConnector(t *testing.T) {
	r := &recorder{}
	r.run(func() {
		connect.Verify(r, opener(broken{cols: []string{"id", "city"}, rows: rows}), twoRows())
	})

	if r.failed {
		t.Errorf("a conforming connector was refused: %v", r.msgs)
	}
}

func TestAnEmptySuiteIsRefused(t *testing.T) {
	r := &recorder{}
	r.run(func() { connect.Verify(r, opener(broken{}), nil) })

	if !r.failed {
		t.Error("Verify accepted no fixtures; a suite with nothing to run passes " +
			"and proves nothing")
	}
}
