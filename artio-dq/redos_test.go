package dq

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

func writeStrings(t *testing.T, values ...string) string {
	t.Helper()
	schema := arrow.NewSchema([]arrow.Field{{Name: "s", Type: arrow.BinaryTypes.String, Nullable: true}}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, schema)
	defer b.Release()
	b.Field(0).(*array.StringBuilder).AppendValues(values, nil)
	rec := b.NewRecord()
	defer rec.Release()
	path := filepath.Join(t.TempDir(), "s.parquet")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(schema, f, parquet.NewWriterProperties(), pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return path
}

// matches_pattern falls back to a backtracking engine for lookaround, and a
// backtracking engine takes exponential time on a pattern like this one:
// 3.24 s at n=24 in the pentest, doubling with each character. A value must
// not be able to hang the run; a match that runs out of time fails the rule,
// saying so, rather than counting as an ordinary mismatch or never returning.
func TestCatastrophicPatternFailsTheRuleInsteadOfHanging(t *testing.T) {
	path := writeStrings(t, "ok", strings.Repeat("a", 32), strings.Repeat("a", 32)+"c")
	for _, onFail := range []string{"", "warn"} {
		rule := Rule{Check: "matches_pattern", Column: "s", Pattern: `^(a+)+(?=b)$`, OnFail: onFail}
		type outcome struct {
			res []Result
			err error
		}
		done := make(chan outcome, 1)
		start := time.Now()
		go func() {
			res, err := Evaluate([]string{path}, []Rule{rule}, nil)
			done <- outcome{res, err}
		}()
		select {
		case o := <-done:
			if o.err != nil {
				t.Fatal(o.err)
			}
			want := "fail"
			if onFail == "warn" {
				want = "warn"
			}
			if o.res[0].Verdict != want || !strings.Contains(o.res[0].Detail, "timed out") {
				t.Fatalf("verdict %q detail %q; want %s naming the timeout", o.res[0].Verdict, o.res[0].Detail, want)
			}
			// One timeout stops the rule: the second hostile value is not
			// given another full timeout.
			if took := time.Since(start); took > patternTimeout+2*time.Second {
				t.Fatalf("took %s; one timeout (%s) should end the rule", took, patternTimeout)
			}
		case <-time.After(15 * time.Second):
			t.Fatal("matches_pattern did not return within 15 s")
		}
	}
}

func TestPatternTimeoutIsBounded(t *testing.T) {
	if patternTimeout <= 0 || patternTimeout > 3*time.Second {
		t.Fatalf("patternTimeout = %s; want set, and no longer than the ETL predicate's 3 s", patternTimeout)
	}
}
