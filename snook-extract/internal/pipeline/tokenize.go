package pipeline

import (
	"fmt"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
)

// Tokenizer protects one value. tokstage implements it; the interface keeps
// this package free of the cipher and lets the stage be tested against a stub
// that fails on demand.
type Tokenizer interface {
	Names() []string
	Protects(column string) bool
	Apply(column, value string) (string, error)
}

// Tokenize is the tokenize stage: it rewrites the protected columns of a batch
// and hands on the rest untouched.
//
// It sits between read and write, so a protected value exists in the clear only
// in the batch this stage is holding — never in a file, a spill or a page
// cache. That is the whole of §4.1's guarantee, and it is one stage now rather
// than the same edit made four times in four writers.
type Tokenize struct {
	tok   Tokenizer
	alloc memory.Allocator
}

// NewTokenize returns nil when nothing is declared, so the caller can append it
// to the transform list unconditionally.
func NewTokenize(tok Tokenizer) *Tokenize {
	if tok == nil || len(tok.Names()) == 0 {
		return nil
	}
	return &Tokenize{tok: tok, alloc: memory.NewGoAllocator()}
}

func (t *Tokenize) Name() string { return "tokenize" }

// Check verifies that every column the contract protects is present and is
// text, before a single row is read.
//
// Both failures are silent otherwise. A protected column the source does not
// return means a file entirely in the clear under a contract that says
// otherwise; a protected column that is not text never reaches the string
// branch, so it is written exactly as it was read while the catalog advertises
// it as protected.
func (t *Tokenize) Check(schema *arrow.Schema) error {
	if t == nil {
		return nil
	}
	for _, name := range t.tok.Names() {
		idx := schema.FieldIndices(name)
		if len(idx) == 0 {
			// Arrow's lookup is case-sensitive; the contract names source
			// columns and engines disagree about case.
			for i, f := range schema.Fields() {
				if strings.EqualFold(f.Name, name) {
					idx = []int{i}
					break
				}
			}
		}
		if len(idx) == 0 {
			return fmt.Errorf(
				"tokenization names column %q, which this source does not produce; "+
					"refusing to write a file the contract claims is protected", name)
		}
		if schema.Field(idx[0]).Type.ID() != arrow.STRING {
			return fmt.Errorf(
				"column %q is declared protected but is not text, and only text "+
					"columns can be format-preserved; cast it at the source or set "+
					"its mode to none", name)
		}
	}
	return nil
}

// Apply rewrites the protected columns of one batch.
func (t *Tokenize) Apply(rec arrow.Record) (arrow.Record, error) {
	if t == nil {
		return rec, nil
	}
	schema := rec.Schema()
	cols := make([]arrow.Array, rec.NumCols())
	changed := false
	for i := range cols {
		cols[i] = rec.Column(i)
	}
	for i, f := range schema.Fields() {
		if !t.tok.Protects(f.Name) {
			continue
		}
		src, ok := cols[i].(*array.String)
		if !ok {
			// Check() should have caught this before any row was read; if the
			// schema changed underneath us, stop rather than pass it through.
			return nil, fmt.Errorf("column %q is not text", f.Name)
		}
		b := array.NewStringBuilder(t.alloc)
		for row := 0; row < src.Len(); row++ {
			if src.IsNull(row) {
				b.AppendNull()
				continue
			}
			out, err := t.tok.Apply(f.Name, src.Value(row))
			if err != nil {
				b.Release()
				// Which column, and where in the batch. The per-row position
				// was free when this lived inside the writer's row loop; it
				// has to be carried deliberately now, and a failure that says
				// only "a value was refused" is not worth much at 2am.
				return nil, fmt.Errorf("column %s, row %d of this batch: %w",
					f.Name, row+1, err)
			}
			b.Append(out)
		}
		cols[i] = b.NewArray()
		b.Release()
		changed = true
	}
	if !changed {
		return rec, nil
	}
	return array.NewRecord(schema, cols, rec.NumRows()), nil
}
