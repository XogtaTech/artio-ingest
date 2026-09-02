package pipeline

import (
	"context"
	"fmt"
	"strconv"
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
	// ApplyColumn protects a whole column's values at once, because the vault's
	// interface is a batch: resolving a card column value-by-value would be one
	// round trip per row. present marks the non-null entries.
	ApplyColumn(column string, values []string, present []bool) ([]string, error)
}

// subjectAware is implemented by a tokenizer that has columns keyed by a
// subject rather than by the column — encrypt mode. A separate, optional
// interface so a contract without encrypt columns needs no change here and no
// caller has to know the difference.
type subjectAware interface {
	SubjectColumn(column string) string
	ApplyColumnWithSubjects(ctx context.Context, column string,
		values []string, present []bool, subjects []string) ([]string, error)
}

// columnAsStrings reads a named column out of the record as text.
//
// Case-insensitive for the same reason the contract's column matching is: the
// contract names source columns and engines disagree about case.
func columnAsStrings(rec arrow.Record, name string) ([]string, error) {
	idx := -1
	for i := 0; i < int(rec.NumCols()); i++ {
		if strings.EqualFold(rec.Schema().Field(i).Name, name) {
			idx = i
			break
		}
	}
	if idx < 0 {
		return nil, fmt.Errorf("not present in this record")
	}
	out := make([]string, rec.Column(idx).Len())
	switch a := rec.Column(idx).(type) {
	case *array.String:
		for i := 0; i < a.Len(); i++ {
			if !a.IsNull(i) {
				out[i] = a.Value(i)
			}
		}
	case *array.Int64:
		for i := 0; i < a.Len(); i++ {
			if !a.IsNull(i) {
				out[i] = strconv.FormatInt(a.Value(i), 10)
			}
		}
	case *array.Int32:
		for i := 0; i < a.Len(); i++ {
			if !a.IsNull(i) {
				out[i] = strconv.FormatInt(int64(a.Value(i)), 10)
			}
		}
	default:
		return nil, fmt.Errorf("of type %s, which cannot name a subject", rec.Column(idx).DataType())
	}
	return out, nil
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
		values := make([]string, src.Len())
		present := make([]bool, src.Len())
		for row := 0; row < src.Len(); row++ {
			if src.IsNull(row) {
				continue
			}
			values[row] = src.Value(row)
			present[row] = true
		}
		// A column whose key belongs to a person needs that person's
		// identifier, read from the same record as the value it keys. There is
		// nowhere else it could correctly come from: a subject resolved from
		// anywhere but this row would attribute this row's data to someone
		// else.
		var protected []string
		var err error
		if sa, ok := t.tok.(subjectAware); ok && sa.SubjectColumn(f.Name) != "" {
			subjectCol := sa.SubjectColumn(f.Name)
			subjects, serr := columnAsStrings(rec, subjectCol)
			if serr != nil {
				return nil, fmt.Errorf(
					"column %s is keyed on %q, which is %w — an encrypt column "+
						"cannot be protected without it", f.Name, subjectCol, serr)
			}
			protected, err = sa.ApplyColumnWithSubjects(
				context.Background(), f.Name, values, present, subjects)
		} else {
			protected, err = t.tok.ApplyColumn(f.Name, values, present)
		}
		if err != nil {
			return nil, fmt.Errorf("column %s: %w", f.Name, err)
		}
		if len(protected) != len(values) {
			return nil, fmt.Errorf(
				"column %s: %d values in, %d out — positional alignment is lost",
				f.Name, len(values), len(protected))
		}
		b := array.NewStringBuilder(t.alloc)
		for row := range protected {
			if !present[row] {
				b.AppendNull()
				continue
			}
			b.Append(protected[row])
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
