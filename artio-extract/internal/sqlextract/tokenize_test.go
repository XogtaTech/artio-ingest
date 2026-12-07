package sqlextract

import (
	"bytes"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	_ "modernc.org/sqlite"

	"github.com/xogtatech/artio-ingest/artio-dq"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// These exercise the whole read → validate → tokenize → write chain against a
// real result set, which is the part the pipeline package's own tests cannot
// cover: they use an in-memory reader, and the thing most likely to break in a
// port is the reader.

// stubTok is applied from several transform workers at once now that the
// pipeline overlaps batches, so the count is atomic.
type stubTok struct {
	names   []string
	failOn  string
	applied atomic.Int64
}

func (s *stubTok) Names() []string { return s.names }

func (s *stubTok) Protects(col string) bool {
	for _, n := range s.names {
		if strings.EqualFold(n, col) {
			return true
		}
	}
	return false
}

func (s *stubTok) Apply(col, value string) (string, error) {
	if value == s.failOn {
		return "", fmt.Errorf("refusing %q", value)
	}
	s.applied.Add(1)
	return "XX" + strings.Repeat("*", len(value)-2), nil
}

func stages(t *testing.T, tok *stubTok, rules ...dq.Rule) []pipeline.Transform {
	t.Helper()
	var out []pipeline.Transform
	if len(rules) > 0 {
		v, err := pipeline.NewValidate(rules)
		if err != nil {
			t.Fatal(err)
		}
		out = append(out, v)
	}
	if tok != nil {
		out = append(out, pipeline.NewTokenize(tok))
	}
	return out
}

func patientDB(t *testing.T) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`
		CREATE TABLE patient (id INTEGER, ssn TEXT, note TEXT);
		INSERT INTO patient VALUES
			(1, '962-75-2585', 'first'),
			(2, '750-12-3203', 'second'),
			(3, NULL, 'third');`); err != nil {
		t.Fatal(err)
	}
	return db
}

// The claim this platform makes is that cleartext never reaches disk. The way
// to test a claim about a file is to read the file.
func TestNoCleartextIsEverWritten(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}}

	rows, _, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100,
		stages(t, tok))
	if err != nil {
		t.Fatal(err)
	}
	if rows != 3 {
		t.Fatalf("rows = %d, want 3", rows)
	}
	if tok.applied.Load() != 2 {
		t.Errorf("applied to %d values, want 2 (the third is NULL)", tok.applied.Load())
	}

	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"962-75-2585", "750-12-3203"} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Errorf("the source value %q is in the written file", secret)
		}
	}
	if !bytes.Contains(raw, []byte("first")) {
		t.Error("an unprotected column was altered")
	}
}

// The order that matters: a rule about the source values only passes if
// validate ran before tokenize.
func TestValidateSeesSourceValuesNotTokens(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}}
	v, err := pipeline.NewValidate([]dq.Rule{{
		Check: "matches_pattern", Column: "ssn",
		Pattern: `^\d{3}-\d{2}-\d{4}$`, OnFail: "fail",
	}})
	if err != nil {
		t.Fatal(err)
	}
	st := []pipeline.Transform{v, pipeline.NewTokenize(tok)}

	if _, _, _, err := Extract(db, "SELECT ssn FROM patient", out, 100, st); err != nil {
		t.Fatal(err)
	}
	res := v.Results()
	if len(res) != 1 || res[0].Verdict != "pass" {
		t.Fatalf("the rule was applied to the wrong values: %+v", res)
	}
}

// A refusal mid-stream stops the run, and says which stage and which column.
func TestARefusalStopsTheRun(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}, failOn: "750-12-3203"}

	_, _, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100,
		stages(t, tok))
	if err == nil {
		t.Fatal("the write completed despite the stage refusing a value")
	}
	for _, want := range []string{"tokenize", "ssn"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error should mention %q: %v", want, err)
		}
	}
}

// A column the contract says is protected but the query does not return would
// otherwise produce a file that is fully in the clear and fully trusted.
func TestAProtectedColumnMustBePresent(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"card_number"}}

	_, _, _, err := Extract(db, "SELECT id, ssn FROM patient", out, 100, stages(t, tok))
	if err == nil {
		t.Fatal("a missing protected column was accepted")
	}
	if !strings.Contains(err.Error(), "card_number") {
		t.Errorf("the error should name the column: %v", err)
	}
}

// An integer column never becomes a string array, so it would be written
// untouched while the contract claimed it was protected.
func TestANonTextProtectedColumnIsRefused(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"id"}}

	_, _, _, err := Extract(db, "SELECT id, ssn FROM patient", out, 100, stages(t, tok))
	if err == nil {
		t.Fatal("an integer column declared protected was accepted")
	}
	if !strings.Contains(err.Error(), "text") {
		t.Errorf("the error should explain why: %v", err)
	}
}

// Case-insensitive: the contract names source columns and engines disagree.
func TestProtectionMatchesColumnNamesCaseInsensitively(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"SSN"}}

	if _, _, _, err := Extract(db, "SELECT ssn FROM patient", out, 100,
		stages(t, tok)); err != nil {
		t.Fatal(err)
	}
	if tok.applied.Load() != 2 {
		t.Errorf("applied to %d values, want 2", tok.applied.Load())
	}
}

// Nothing declared means nothing changes: the ordinary path must be untouched.
func TestNoStagesLeavesEverythingAlone(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")

	if _, _, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100,
		nil); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte("962-75-2585")) {
		t.Error("a contract declaring no protection should write the source values")
	}
}

// Batching is the reader's job now. Rows must not be lost or duplicated when a
// result set spans several batches.
func TestSmallBatchesPreserveEveryRow(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}}

	rows, _, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 1,
		stages(t, tok))
	if err != nil {
		t.Fatal(err)
	}
	if rows != 3 {
		t.Fatalf("rows = %d across single-row batches, want 3", rows)
	}
	if tok.applied.Load() != 2 {
		t.Errorf("applied to %d values, want 2", tok.applied.Load())
	}
}

func (s *stubTok) ApplyColumn(col string, values []string, present []bool) ([]string, error) {
	out := make([]string, len(values))
	copy(out, values)
	for i := range values {
		if present != nil && !present[i] {
			continue
		}
		v, err := s.Apply(col, values[i])
		if err != nil {
			return nil, err
		}
		out[i] = v
	}
	return out, nil
}
