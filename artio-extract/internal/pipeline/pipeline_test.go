package pipeline

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-dq"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// memReader stands in for a source: two batches of the same schema.
type memReader struct {
	schema *arrow.Schema
	recs   []arrow.Record
	i      int
}

func newMemReader(t *testing.T, batches [][]string) *memReader {
	t.Helper()
	schema := arrow.NewSchema([]arrow.Field{
		{Name: "ssn", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "note", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	var recs []arrow.Record
	for _, vals := range batches {
		b := array.NewRecordBuilder(memory.NewGoAllocator(), schema)
		for _, v := range vals {
			if v == "" {
				b.Field(0).(*array.StringBuilder).AppendNull()
			} else {
				b.Field(0).(*array.StringBuilder).Append(v)
			}
			b.Field(1).(*array.StringBuilder).Append("keep")
		}
		recs = append(recs, b.NewRecord())
		b.Release()
	}
	return &memReader{schema: schema, recs: recs}
}

func (m *memReader) Schema() *arrow.Schema { return m.schema }
func (m *memReader) Fields() []manifest.Field {
	return []manifest.Field{{Name: "ssn", Type: "varchar"}, {Name: "note", Type: "varchar"}}
}
func (m *memReader) Next() (arrow.Record, error) {
	if m.i >= len(m.recs) {
		return nil, io.EOF
	}
	r := m.recs[m.i]
	m.i++
	return r, nil
}
func (m *memReader) Close() error { return nil }

// spyTok records what it was asked to protect, so a test can prove the
// validate stage ran first. Locked, because Run applies the stage to several
// batches at once and a Tokenizer must be safe for that.
type spyTok struct {
	mu   sync.Mutex
	seen []string
	fail string
}

func (s *spyTok) Names() []string        { return []string{"ssn"} }
func (s *spyTok) Protects(c string) bool { return strings.EqualFold(c, "ssn") }
func (s *spyTok) Apply(c, v string) (string, error) {
	if v == s.fail {
		return "", io.ErrUnexpectedEOF
	}
	s.mu.Lock()
	s.seen = append(s.seen, v)
	s.mu.Unlock()
	return "999-99-9999", nil
}

func TestStagesRunInOrderAndProduceAProtectedFile(t *testing.T) {
	r := newMemReader(t, [][]string{
		{"962-75-2585", "750-12-3203"},
		{"494-28-6428", ""},
	})
	out := filepath.Join(t.TempDir(), "out.parquet")
	w, err := NewParquetWriter(out, r.Schema())
	if err != nil {
		t.Fatal(err)
	}

	// A rule describing the *source* values. If validate ran after tokenize it
	// would be looking at ciphertext and this would fail.
	v, err := NewValidate([]dq.Rule{{
		Check: "matches_pattern", Column: "ssn",
		Pattern: `^\d{3}-\d{2}-\d{4}$`, OnFail: "fail",
	}})
	if err != nil {
		t.Fatal(err)
	}
	tok := &spyTok{}
	tk := NewTokenize(tok)
	if err := tk.Check(r.Schema()); err != nil {
		t.Fatal(err)
	}

	rows, err := Run(r, []Transform{v, tk}, w)
	if err != nil {
		t.Fatal(err)
	}
	if rows != 4 {
		t.Errorf("rows = %d, want 4", rows)
	}

	// validate saw the source values, not the tokens.
	res := v.Results()
	if len(res) != 1 || res[0].Verdict != "pass" {
		t.Fatalf("validate ran on the wrong values: %+v", res)
	}
	// tokenize was handed the source values too, and skipped the null.
	if len(tok.seen) != 3 {
		t.Errorf("tokenized %d values, want 3 (one is null)", len(tok.seen))
	}

	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"962-75-2585", "750-12-3203", "494-28-6428"} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Errorf("source value %q reached the file", secret)
		}
	}
	if !bytes.Contains(raw, []byte("keep")) {
		t.Error("an unprotected column was altered")
	}
}

// A refusal in any stage stops the run and names the stage, so a failure says
// where it happened rather than only that it did.
func TestAStageFailureNamesTheStage(t *testing.T) {
	r := newMemReader(t, [][]string{{"962-75-2585"}})
	out := filepath.Join(t.TempDir(), "out.parquet")
	w, err := NewParquetWriter(out, r.Schema())
	if err != nil {
		t.Fatal(err)
	}
	tk := NewTokenize(&spyTok{fail: "962-75-2585"})

	_, err = Run(r, []Transform{tk}, w)
	if err == nil {
		t.Fatal("the run completed despite the tokenize stage refusing")
	}
	if !strings.Contains(err.Error(), "tokenize") {
		t.Errorf("error should name the stage: %v", err)
	}
}

// The checks that must happen before a row is read.
func TestCheckRefusesAnAbsentOrNonTextColumn(t *testing.T) {
	tk := NewTokenize(&spyTok{})

	absent := arrow.NewSchema([]arrow.Field{
		{Name: "other", Type: arrow.BinaryTypes.String}}, nil)
	if err := tk.Check(absent); err == nil ||
		!strings.Contains(err.Error(), "ssn") {
		t.Errorf("an absent protected column should be refused by name: %v", err)
	}

	wrongType := arrow.NewSchema([]arrow.Field{
		{Name: "ssn", Type: arrow.PrimitiveTypes.Int64}}, nil)
	if err := tk.Check(wrongType); err == nil ||
		!strings.Contains(err.Error(), "text") {
		t.Errorf("a non-text protected column should be refused: %v", err)
	}

	ok := arrow.NewSchema([]arrow.Field{
		{Name: "SSN", Type: arrow.BinaryTypes.String}}, nil)
	if err := tk.Check(ok); err != nil {
		t.Errorf("column names should match case-insensitively: %v", err)
	}
}

// Nothing declared means the stages are absent, not merely inert.
func TestNoRulesAndNoProtectionMeansNoStages(t *testing.T) {
	if NewTokenize(nil) != nil {
		t.Error("a nil tokenizer should produce no stage")
	}
	v, err := NewValidate(nil)
	if err != nil {
		t.Fatal(err)
	}
	if v != nil {
		t.Error("no rules should produce no stage")
	}
}

func (s *spyTok) ApplyColumn(col string, values []string, present []bool) ([]string, error) {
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
