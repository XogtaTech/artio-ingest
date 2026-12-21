// Package dq evaluates a contract's column-scoped data quality rules over
// Parquet data.
//
// It is a module of its own because two binaries need the same answer.
// artio-extract checks the rows it just pulled, which rejects a bad batch
// before it is written anywhere. artio-load checks the files handed to it by
// flows that never ran an extract — where the data came from somebody else and
// is trusted least. Column checks belong to ingestion, so they cannot depend on
// who produced the file; and two copies of these semantics would drift, which
// is the failure this package exists to prevent rather than repeat.
//
// Reading is the caller's job: artio-extract opens a local file it wrote
// moments ago, artio-load reads through the table's FileIO and may be pulling
// from object storage.
package dq

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"math"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/dlclark/regexp2"
)

// Opener yields readable Parquet bytes for a path. The io.Closer may be nil.
type Opener func(path string) (parquet.ReaderAtSeeker, io.Closer, error)

// LocalOpener reads from the filesystem.
func LocalOpener(path string) (parquet.ReaderAtSeeker, io.Closer, error) {
	f, err := os.Open(path) // #nosec G304 -- path is an artio-load -input-manifest data file (checkDQ, or the local half of mixedOpener/sourceOpener); opened read-only
	if err != nil {
		return nil, nil, err
	}
	return f, f, nil
}

// BytesOpener adapts a fetch-the-whole-object reader, which is how artio-load
// already reads Parquet through a table's FileIO.
func BytesOpener(read func(path string) ([]byte, error)) Opener {
	return func(path string) (parquet.ReaderAtSeeker, io.Closer, error) {
		b, err := read(path)
		if err != nil {
			return nil, nil, err
		}
		return bytes.NewReader(b), nil, nil
	}
}

// Rule mirrors contract dq.rules[]. Field names match the contract's YAML and
// the API's JSON so a rule survives the trip without translation.
type Rule struct {
	Check   string   `json:"check"`
	Column  string   `json:"column,omitempty"`
	Columns []string `json:"columns,omitempty"`
	Values  []string `json:"values,omitempty"`
	Pattern string   `json:"pattern,omitempty"`
	Min     *float64 `json:"min,omitempty"`
	Max     *float64 `json:"max,omitempty"`
	Value   *float64 `json:"value,omitempty"`
	OnFail  string   `json:"on_fail,omitempty"`
}

// Result is one rule's verdict. Verdict is pass, warn or fail.
type Result struct {
	Check   string   `json:"check"`
	Columns []string `json:"columns,omitempty"`
	Verdict string   `json:"verdict"`
	Detail  string   `json:"detail"`
}

// Failed reports whether any result is a hard failure.
func Failed(results []Result) bool {
	for _, r := range results {
		if r.Verdict == "fail" {
			return true
		}
	}
	return false
}

// ColumnChecks are the rules this package evaluates. The row-count rules are
// answered from the manifest by artio-run and are deliberately absent.
var ColumnChecks = map[string]bool{
	"not_null":        true,
	"accepted_values": true,
	"accepted_range":  true,
	"matches_pattern": true,
	"max_length":      true,
	"unique":          true,
}

const maxExamples = 3

// patternTimeout bounds one matches_pattern match on the backtracking
// (lookaround) path. A backtracking engine takes exponential time on a pattern
// like ^(a+)+(?=b)$; the ETL predicate engine bounds RLIKE at 3 s, and a DQ
// rule checks every row, so this is tighter.
const patternTimeout = time.Second

// evaluator is one rule's accumulating state across record batches.
type evaluator struct {
	rule     Rule
	cols     []string
	bad      int64
	examples []string
	seen     map[string]struct{} // unique only
	dupes    int64
	setup    error               // a rule that cannot be run at all
	accepted map[string]struct{} // accepted_values only
	re       *regexp.Regexp      // matches_pattern, RE2 path
	re2      *regexp2.Regexp     // matches_pattern, lookaround path
}

// Evaluate reads every path once and returns one Result per rule, in rule
// order. Multiple paths are the parallel extract's parts: a uniqueness check
// has to span them, so state accumulates across the whole set rather than
// resetting per file.
func Evaluate(paths []string, rules []Rule, open Opener) ([]Result, error) {
	var evals []*evaluator
	for _, r := range rules {
		if !ColumnChecks[r.Check] {
			continue
		}
		evals = append(evals, newEvaluator(r))
	}
	if len(evals) == 0 {
		return nil, nil
	}
	if open == nil {
		open = LocalOpener
	}

	var rows int64
	for _, path := range paths {
		n, err := scanOne(path, evals, open)
		if err != nil {
			return nil, err
		}
		rows += n
	}

	out := make([]Result, 0, len(evals))
	for _, e := range evals {
		out = append(out, e.result(rows))
	}
	return out, nil
}

func scanOne(path string, evals []*evaluator, open Opener) (int64, error) {
	r, closer, err := open(path)
	if err != nil {
		return 0, fmt.Errorf("dq: open %s: %w", path, err)
	}
	if closer != nil {
		defer closer.Close()
	}
	pf, err := file.NewParquetReader(r)
	if err != nil {
		return 0, fmt.Errorf("dq: read %s: %w", path, err)
	}
	defer pf.Close()
	rdr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{BatchSize: 8192},
		memory.DefaultAllocator)
	if err != nil {
		return 0, fmt.Errorf("dq: arrow reader: %w", err)
	}
	rr, err := rdr.GetRecordReader(context.Background(), nil, nil)
	if err != nil {
		return 0, fmt.Errorf("dq: record reader: %w", err)
	}
	defer rr.Release()

	var rows int64
	for rr.Next() {
		rec := rr.Record()
		rows += rec.NumRows()
		for _, e := range evals {
			e.batch(rec)
		}
	}
	if err := rr.Err(); err != nil {
		return 0, fmt.Errorf("dq: scan %s: %w", path, err)
	}
	return rows, nil
}

func newEvaluator(r Rule) *evaluator {
	e := &evaluator{rule: r}
	e.cols = r.Columns
	if len(e.cols) == 0 && r.Column != "" {
		e.cols = []string{r.Column}
	}
	if len(e.cols) == 0 {
		e.setup = fmt.Errorf("names no column")
	}
	switch r.Check {
	case "accepted_values":
		if len(r.Values) == 0 {
			e.setup = fmt.Errorf("no accepted values given, which would accept everything")
			break
		}
		e.accepted = make(map[string]struct{}, len(r.Values))
		for _, v := range r.Values {
			e.accepted[v] = struct{}{}
		}
	case "accepted_range":
		if r.Min == nil && r.Max == nil {
			e.setup = fmt.Errorf("needs at least one of min or max")
		}
	case "max_length":
		if r.Value == nil {
			e.setup = fmt.Errorf("needs a length")
		}
	case "matches_pattern":
		if r.Pattern == "" {
			e.setup = fmt.Errorf("needs a pattern")
			break
		}
		// RE2 first: it is linear-time and covers most patterns. The product's
		// own suggested PAN rule uses a negative lookahead, which RE2 cannot
		// compile by design, so fall back to a backtracking engine rather than
		// refuse a pattern this platform proposed.
		if re, err := regexp.Compile(r.Pattern); err == nil {
			e.re = re
			break
		}
		re2, err := regexp2.Compile(r.Pattern, regexp2.None)
		if err != nil {
			e.setup = fmt.Errorf("pattern does not compile: %v", err)
			break
		}
		re2.MatchTimeout = patternTimeout
		e.re2 = re2
	case "unique":
		e.seen = map[string]struct{}{}
	}
	return e
}

func (e *evaluator) batch(rec arrow.Record) {
	if e.setup != nil {
		return
	}
	sch := rec.Schema()
	idx := make([]int, 0, len(e.cols))
	for _, name := range e.cols {
		found := sch.FieldIndices(name)
		if len(found) == 0 {
			e.setup = fmt.Errorf("column %q is not in the extract", name)
			return
		}
		idx = append(idx, found[0])
	}
	n := int(rec.NumRows())

	if e.rule.Check == "unique" {
		arrs := make([]arrow.Array, len(idx))
		for k, ci := range idx {
			arrs[k] = rec.Column(ci)
		}
		var sb strings.Builder
		for i := 0; i < n; i++ {
			sb.Reset()
			for k, a := range arrs {
				if k > 0 {
					sb.WriteByte(0x1f) // unit separator: not a value byte
				}
				if a.IsNull(i) {
					sb.WriteString("\x00NULL")
					continue
				}
				s, _ := stringAt(a, i)
				sb.WriteString(s)
			}
			key := sb.String()
			if _, dup := e.seen[key]; dup {
				e.dupes++
				e.addExample(strings.ReplaceAll(key, "\x1f", "|"))
				continue
			}
			e.seen[key] = struct{}{}
		}
		return
	}

	for k, ci := range idx {
		a := rec.Column(ci)
		name := e.cols[k]
		for i := 0; i < n; i++ {
			switch e.rule.Check {
			case "not_null":
				if a.IsNull(i) {
					e.bad++
					e.addExample(name)
				}
			case "accepted_values":
				if a.IsNull(i) {
					continue
				}
				s, _ := stringAt(a, i)
				if _, ok := e.accepted[s]; !ok {
					e.bad++
					e.addExample(s)
				}
			case "accepted_range":
				if a.IsNull(i) {
					continue
				}
				v, ok := floatAt(a, i)
				if !ok {
					e.bad++
					s, _ := stringAt(a, i)
					e.addExample(s + " (not a number)")
					continue
				}
				if (e.rule.Min != nil && v < *e.rule.Min) ||
					(e.rule.Max != nil && v > *e.rule.Max) {
					e.bad++
					e.addExample(strconv.FormatFloat(v, 'g', -1, 64))
				}
			case "matches_pattern":
				if a.IsNull(i) {
					continue
				}
				s, _ := stringAt(a, i)
				ok, err := e.matches(s)
				if err != nil {
					// The rule could not be evaluated on this value, so it
					// cannot claim a verdict on the data: it fails, and the
					// rest of the column is not offered another timeout.
					e.setup = fmt.Errorf("pattern timed out after %s on a value (%s); "+
						"the rule cannot be evaluated — simplify the pattern (nested "+
						"quantifiers backtrack exponentially)", patternTimeout, describe(s))
					return
				}
				if !ok {
					e.bad++
					e.addExample(s)
				}
			case "max_length":
				if a.IsNull(i) {
					continue
				}
				s, _ := stringAt(a, i)
				if float64(utf8.RuneCountInString(s)) > *e.rule.Value {
					e.bad++
					e.addExample(fmt.Sprintf("%d chars", utf8.RuneCountInString(s)))
				}
			}
		}
	}
}

// matches reports whether s matches the rule's pattern. The RE2 path is
// linear-time; the backtracking path is bounded by patternTimeout and reports
// running out of it as an error, never as a mismatch.
func (e *evaluator) matches(s string) (bool, error) {
	if e.re != nil {
		return e.re.MatchString(s), nil
	}
	return e.re2.MatchString(s)
}

func (e *evaluator) addExample(s string) {
	if len(e.examples) >= maxExamples {
		return
	}
	s = describe(s)
	for _, have := range e.examples {
		if have == s {
			return
		}
	}
	e.examples = append(e.examples, s)
}

// describe renders a failing value as its shape rather than itself.
//
// These examples land in the run manifest and in the log stream, and the run
// manifest is a record that gets copied around — the platform says so about the
// DSN it masks for the same reason. A rule that fires on a bad value used to
// print the value, and the values a DQ rule fires on are the ones most likely
// to matter: a card number in the wrong column, an email that failed a pattern,
// an identifier outside its accepted set.
//
// The sharpest case is the platform's own card-txn contract, which carries
//
//	matches_pattern  ^(?!.*\b\d{13,19}\b).*$
//
// on two columns — a rule whose whole purpose is to catch a PAN somewhere it
// should not be. It found one and then wrote it into the manifest.
//
// What is kept is what diagnosis actually needs: how long the value was, what
// kind of characters it held, and a short digest so an operator can tell two
// examples apart and match a value they hold against one they do not. The
// digest is of the value alone, so the same bad value looks the same across
// runs, which is what makes a repeated failure recognisable.
func describe(s string) string {
	sum := sha256.Sum256([]byte(s))
	return fmt.Sprintf("%s len=%d sha256:%x", shapeOf(s), len(s), sum[:4])
}

// shapeOf names the character classes present, in a fixed order, so that
// "digits" and "digits+letters" are distinguishable at a glance.
func shapeOf(s string) string {
	if s == "" {
		return "empty"
	}
	var digits, letters, spaces, other bool
	for _, r := range s {
		switch {
		case r >= '0' && r <= '9':
			digits = true
		case unicode.IsLetter(r):
			letters = true
		case unicode.IsSpace(r):
			spaces = true
		default:
			other = true
		}
	}
	parts := make([]string, 0, 4)
	for _, p := range []struct {
		on   bool
		name string
	}{{digits, "digits"}, {letters, "letters"}, {spaces, "spaces"}, {other, "punctuation"}} {
		if p.on {
			parts = append(parts, p.name)
		}
	}

	return strings.Join(parts, "+")
}

func (e *evaluator) result(rows int64) Result {
	res := Result{Check: e.rule.Check, Columns: e.cols}
	label := strings.Join(e.cols, ",")

	if e.setup != nil {
		// A rule that cannot be run is an authoring fault, not a clean pass.
		// Reporting it as a pass is how a contract comes to look like coverage
		// it does not have.
		res.Verdict = "fail"
		if e.rule.OnFail == "warn" {
			res.Verdict = "warn"
		}
		res.Detail = fmt.Sprintf("%s: %v", label, e.setup)
		return res
	}

	bad := e.bad
	if e.rule.Check == "unique" {
		bad = e.dupes
	}
	if bad == 0 {
		res.Verdict = "pass"
		res.Detail = fmt.Sprintf("%s: %d rows checked", label, rows)
		return res
	}
	res.Verdict = "fail"
	if e.rule.OnFail == "warn" {
		res.Verdict = "warn"
	}
	noun := "row(s)"
	if e.rule.Check == "unique" {
		noun = "duplicate(s)"
	}
	detail := fmt.Sprintf("%s: %d %s of %d", label, bad, noun, rows)
	if len(e.examples) > 0 {
		sort.Strings(e.examples)
		detail += " e.g. " + strings.Join(e.examples, ", ")
	}
	res.Detail = detail
	return res
}

// stringAt renders a value the way a contract author would write it.
func stringAt(a arrow.Array, i int) (string, bool) {
	if a.IsNull(i) {
		return "", false
	}
	switch v := a.(type) {
	case *array.String:
		return v.Value(i), true
	case *array.LargeString:
		return v.Value(i), true
	case *array.Binary:
		return string(v.Value(i)), true
	case *array.LargeBinary:
		return string(v.Value(i)), true
	case *array.Boolean:
		return strconv.FormatBool(v.Value(i)), true
	case *array.Int8:
		return strconv.FormatInt(int64(v.Value(i)), 10), true
	case *array.Int16:
		return strconv.FormatInt(int64(v.Value(i)), 10), true
	case *array.Int32:
		return strconv.FormatInt(int64(v.Value(i)), 10), true
	case *array.Int64:
		return strconv.FormatInt(v.Value(i), 10), true
	case *array.Uint8:
		return strconv.FormatUint(uint64(v.Value(i)), 10), true
	case *array.Uint16:
		return strconv.FormatUint(uint64(v.Value(i)), 10), true
	case *array.Uint32:
		return strconv.FormatUint(uint64(v.Value(i)), 10), true
	case *array.Uint64:
		return strconv.FormatUint(v.Value(i), 10), true
	case *array.Float32:
		return strconv.FormatFloat(float64(v.Value(i)), 'g', -1, 32), true
	case *array.Float64:
		return strconv.FormatFloat(v.Value(i), 'g', -1, 64), true
	}
	return a.ValueStr(i), true
}

// floatAt yields a comparable number, including from the string columns a
// database driver may hand back for a numeric type.
func floatAt(a arrow.Array, i int) (float64, bool) {
	if a.IsNull(i) {
		return 0, false
	}
	switch v := a.(type) {
	case *array.Int8:
		return float64(v.Value(i)), true
	case *array.Int16:
		return float64(v.Value(i)), true
	case *array.Int32:
		return float64(v.Value(i)), true
	case *array.Int64:
		return float64(v.Value(i)), true
	case *array.Uint8:
		return float64(v.Value(i)), true
	case *array.Uint16:
		return float64(v.Value(i)), true
	case *array.Uint32:
		return float64(v.Value(i)), true
	case *array.Uint64:
		return float64(v.Value(i)), true
	case *array.Float32:
		return float64(v.Value(i)), true
	case *array.Float64:
		return v.Value(i), true
	}
	s, ok := stringAt(a, i)
	if !ok {
		return 0, false
	}
	f, err := strconv.ParseFloat(strings.TrimSpace(s), 64)
	if err != nil || math.IsNaN(f) {
		return 0, false
	}
	return f, true
}
