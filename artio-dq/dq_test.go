package dq

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// write builds a small Parquet file: an int id, a string code with one null,
// and a string email with one duplicate and one that is not an address.
func write(t *testing.T, dir string) string {
	t.Helper()
	schema := arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.PrimitiveTypes.Int64, Nullable: true},
		{Name: "code", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "email", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)

	b := array.NewRecordBuilder(memory.DefaultAllocator, schema)
	defer b.Release()
	b.Field(0).(*array.Int64Builder).AppendValues([]int64{1, 2, 3, 4}, nil)
	cb := b.Field(1).(*array.StringBuilder)
	cb.Append("M")
	cb.Append("F")
	cb.AppendNull()
	cb.Append("X")
	eb := b.Field(2).(*array.StringBuilder)
	eb.Append("a@example.com")
	eb.Append("b@example.com")
	eb.Append("a@example.com") // duplicate
	eb.Append("nope")          // not an address
	rec := b.NewRecord()
	defer rec.Release()

	path := filepath.Join(dir, "t.parquet")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(schema, f,
		parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy)),
		pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	f.Close()
	return path
}

func f64(v float64) *float64 { return &v }

func TestEvaluate(t *testing.T) {
	path := write(t, t.TempDir())

	cases := []struct {
		name    string
		rule    Rule
		verdict string
		detail  string // substring
	}{
		{"not_null catches the null", Rule{Check: "not_null", Columns: []string{"code"}},
			"fail", "1 row(s) of 4"},
		{"not_null passes a full column", Rule{Check: "not_null", Columns: []string{"id"}},
			"pass", "4 rows checked"},
		{"accepted_values catches the stray", Rule{Check: "accepted_values", Column: "code",
			Values: []string{"M", "F"}}, "fail", "letters len=1"},
		{"accepted_values ignores nulls", Rule{Check: "accepted_values", Column: "code",
			Values: []string{"M", "F", "X"}}, "pass", ""},
		{"accepted_range catches out of bounds", Rule{Check: "accepted_range", Column: "id",
			Min: f64(1), Max: f64(3)}, "fail", "4"},
		{"accepted_range passes inside bounds", Rule{Check: "accepted_range", Column: "id",
			Min: f64(1), Max: f64(4)}, "pass", ""},
		{"max_length catches the long one", Rule{Check: "max_length", Column: "email",
			Value: f64(5)}, "fail", "len=8"},
		{"max_length passes", Rule{Check: "max_length", Column: "code", Value: f64(1)},
			"pass", ""},
		{"unique catches the duplicate", Rule{Check: "unique", Columns: []string{"email"}},
			"fail", "1 duplicate(s)"},
		{"unique passes on a key", Rule{Check: "unique", Columns: []string{"id"}},
			"pass", ""},
		{"matches_pattern catches the non-address", Rule{Check: "matches_pattern",
			Column: "email", Pattern: `^[^@]+@[^@]+$`}, "fail", "letters len=4"},
		{"warn downgrades a failure", Rule{Check: "not_null", Columns: []string{"code"},
			OnFail: "warn"}, "warn", ""},
		{"a rule naming an absent column is not a pass",
			Rule{Check: "not_null", Columns: []string{"nosuch"}}, "fail", "not in the extract"},
		{"accepted_values with no values is not a pass",
			Rule{Check: "accepted_values", Column: "code"}, "fail", "accept everything"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := Evaluate([]string{path}, []Rule{tc.rule}, nil)
			if err != nil {
				t.Fatal(err)
			}
			if len(got) != 1 {
				t.Fatalf("want 1 result, got %d", len(got))
			}
			if got[0].Verdict != tc.verdict {
				t.Errorf("verdict = %q, want %q (detail: %s)",
					got[0].Verdict, tc.verdict, got[0].Detail)
			}
			if tc.detail != "" && !strings.Contains(got[0].Detail, tc.detail) {
				t.Errorf("detail = %q, want it to contain %q", got[0].Detail, tc.detail)
			}
			// And never the value itself. These details go into the run
			// manifest and the log stream, and the values a rule fires on are
			// the ones most likely to be sensitive — that is what makes them
			// fail the rule.
			for _, secret := range []string{"X", "nope", "not an address"} {
				if strings.Contains(got[0].Detail, secret) {
					t.Errorf("detail = %q, which contains the offending value %q",
						got[0].Detail, secret)
				}
			}
		})
	}
}

// The product's own suggested PAN rule uses a negative lookahead, which RE2
// cannot compile. If that silently became "cannot evaluate", a contract would
// claim a check it never ran.
func TestLookaheadPatternIsEvaluated(t *testing.T) {
	path := write(t, t.TempDir())
	rule := Rule{Check: "matches_pattern", Column: "email",
		Pattern: `^(?!.*\b\d{13,19}\b).*$`}
	got, err := Evaluate([]string{path}, []Rule{rule}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if got[0].Verdict != "pass" {
		t.Fatalf("verdict = %q, detail = %q; want pass", got[0].Verdict, got[0].Detail)
	}
	if strings.Contains(got[0].Detail, "compile") {
		t.Fatalf("pattern was not evaluated: %s", got[0].Detail)
	}
}

// A rule set spanning several files must reach one verdict, not one per file.
func TestUniqueSpansParts(t *testing.T) {
	dir := t.TempDir()
	a := write(t, dir)
	sub := filepath.Join(dir, "b")
	if err := os.Mkdir(sub, 0o755); err != nil {
		t.Fatal(err)
	}
	b := write(t, sub)

	got, err := Evaluate([]string{a, b}, []Rule{{Check: "unique", Columns: []string{"id"}}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if got[0].Verdict != "fail" {
		t.Fatalf("ids repeat across the two parts; verdict = %q, detail = %q",
			got[0].Verdict, got[0].Detail)
	}
	if !strings.Contains(got[0].Detail, "of 8") {
		t.Errorf("row count should span both parts: %s", got[0].Detail)
	}
}

// artio-load reads Parquet as bytes through the table's FileIO rather than
// from the filesystem, so the same rules must reach the same verdict that way.
func TestBytesOpenerAgreesWithLocal(t *testing.T) {
	path := write(t, t.TempDir())
	rules := []Rule{
		{Check: "accepted_values", Column: "code", Values: []string{"M", "F"}},
		{Check: "unique", Columns: []string{"email"}},
	}
	local, err := Evaluate([]string{path}, rules, nil)
	if err != nil {
		t.Fatal(err)
	}
	viaBytes, err := Evaluate([]string{path}, rules, BytesOpener(os.ReadFile))
	if err != nil {
		t.Fatal(err)
	}
	for i := range local {
		if local[i].Verdict != viaBytes[i].Verdict || local[i].Detail != viaBytes[i].Detail {
			t.Errorf("rule %d: local %+v, bytes %+v", i, local[i], viaBytes[i])
		}
	}
	if local[0].Verdict != "fail" {
		t.Fatalf("expected the stray code to fail: %+v", local[0])
	}
}

func TestNoRulesReadsNothing(t *testing.T) {
	got, err := Evaluate([]string{"/nonexistent/file.parquet"},
		[]Rule{{Check: "row_count_min", Value: f64(1)}}, nil)
	if err != nil {
		t.Fatalf("row-count rules belong to artio-run; this should not open the file: %v", err)
	}
	if got != nil {
		t.Fatalf("want no results, got %v", got)
	}
}

// The rule that catches a card number must not print the card number.
//
// The platform's own card-txn contract carries this pattern on two columns:
//
//	matches_pattern  ^(?!.*\b\d{13,19}\b).*$
//
// Its whole purpose is to notice a PAN somewhere it should not be. It used to
// find one and then write it into the run manifest and the log stream, which
// turns a control into a second copy of the thing it was guarding — in a file
// the platform's own documentation describes as one that gets copied around.
func TestThePANRuleDoesNotPrintThePAN(t *testing.T) {
	const pan = "4111111111111111"
	dir := t.TempDir()
	path := writePAN(t, dir, pan)

	got, err := Evaluate([]string{path}, []Rule{{
		Check: "matches_pattern", Column: "note", Pattern: `^(?!.*\b\d{13,19}\b).*$`,
	}}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 {
		t.Fatalf("want 1 result, got %d", len(got))
	}
	if got[0].Verdict == "pass" {
		t.Fatal("the rule did not fire; the fixture proves nothing")
	}
	if strings.Contains(got[0].Detail, pan) {
		t.Errorf("the detail carries the card number: %q", got[0].Detail)
	}
	// Still useful: the shape says what was wrong without being the thing.
	for _, want := range []string{"digits", "len=", "sha256:"} {
		if !strings.Contains(got[0].Detail, want) {
			t.Errorf("detail %q does not carry %q; the example has stopped being diagnostic",
				got[0].Detail, want)
		}
	}
}

// writePAN writes a one-column file with a card number hiding in a free-text
// field, which is how a PAN reaches a column that was never meant to hold one.
func writePAN(t *testing.T, dir, pan string) string {
	t.Helper()
	schema := arrow.NewSchema([]arrow.Field{
		{Name: "note", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, schema)
	defer b.Release()
	nb := b.Field(0).(*array.StringBuilder)
	nb.Append("harmless")
	nb.Append("refund for card " + pan + " please")
	rec := b.NewRecord()
	defer rec.Release()

	path := filepath.Join(dir, "leak.parquet")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(schema, f,
		parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy)),
		pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	// The parquet writer closes the file it was given.
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	return path
}
