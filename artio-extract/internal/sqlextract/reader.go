package sqlextract

import (
	"database/sql"
	"fmt"
	"io"
	"math/big"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/decimal128"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// Reader is the read stage for a SQL result set: it turns rows into record
// batches and knows nothing about what happens to them afterwards.
//
// This is all that is left of what used to be writeRows. The Parquet writer,
// the batching to disk and the per-value interception have moved to the
// pipeline's own stages, which is why a second SQL-shaped source — Kafka with
// a schema, another driver — is now a type like this one rather than another
// copy of a file writer.
//
// Raw-extract philosophy is unchanged: integers and floats map to their Arrow
// equivalents (unsigned integers as sqlextract.go's integerType says); DECIMAL, DATE, TIME and TIMESTAMP become strings for exact
// textual fidelity; BLOB becomes binary; anything unrecognised becomes a
// string.
type Reader struct {
	rows      RowSource
	cols      []column
	schema    *arrow.Schema
	fields    []manifest.Field
	targets   []any
	rb        *array.RecordBuilder
	batchSize int
	done      bool
}

// RowSource is what the Reader reads rows from. *sql.Rows is one; Postgres's
// COPY path (internal/pgcopy) is the other, and it exists so that path shares
// this reader's type mapping and value conversion instead of keeping its own.
// Two mappings is how -bulk once wrote a boolean column where the manifest,
// described by this package, said string.
type RowSource interface {
	Next() bool
	Scan(dest ...any) error
	Err() error
}

// NewReader inspects the result set and prepares the scan targets. A TINYINT
// is taken as signed; the entry points that hold the connection say otherwise
// for SQL Server and Sybase ASE.
func NewReader(rows *sql.Rows, batchSize int) (*Reader, error) {
	return newReader(rows, batchSize, true)
}

func newReader(rows *sql.Rows, batchSize int, signedTinyint bool) (*Reader, error) {
	cts, err := rows.ColumnTypes()
	if err != nil {
		return nil, fmt.Errorf("column types: %w", err)
	}
	return newSourceReader(rows, cts, batchSize, signedTinyint)
}

// NewSourceReader reads rows from src, typed by cts — the column types the
// same query reports through database/sql. Every scan target it hands to
// src.Scan is a sql.Scanner. A TINYINT is taken as signed.
func NewSourceReader(src RowSource, cts []*sql.ColumnType, batchSize int) (*Reader, error) {
	return newSourceReader(src, cts, batchSize, true)
}

func newSourceReader(src RowSource, cts []*sql.ColumnType, batchSize int, signedTinyint bool) (*Reader, error) {
	if batchSize <= 0 {
		batchSize = 10000
	}
	rows := src
	cols := make([]column, len(cts))
	afields := make([]arrow.Field, len(cts))
	mfields := make([]manifest.Field, len(cts))
	for i, ct := range cts {
		cols[i] = classify(ct, signedTinyint)
		afields[i] = arrow.Field{Name: cols[i].name, Type: arrowType(cols[i].kind), Nullable: true}
		mfields[i] = manifest.Field{Name: cols[i].name, Type: cols[i].desc, Nullable: cols[i].null}
	}
	schema := arrow.NewSchema(afields, nil)

	// One scan target per column, chosen by kind. Null-aware types so SQL NULL
	// survives to Parquet null.
	targets := make([]any, len(cols))
	for i, c := range cols {
		switch c.kind {
		case kindInt8, kindInt16, kindInt32, kindInt64:
			targets[i] = new(sql.NullInt64)
		case kindFloat32, kindFloat64:
			targets[i] = new(sql.NullFloat64)
		default: // strings, decimals, temporals, binary — textual/byte fidelity
			t := &text{scale: -1}
			if _, s, ok := cts[i].DecimalSize(); ok {
				t.scale = int(s)
			}
			targets[i] = t
		}
	}

	return &Reader{
		rows: rows, cols: cols, schema: schema, fields: mfields,
		targets: targets, batchSize: batchSize,
		rb: array.NewRecordBuilder(memory.NewGoAllocator(), schema),
	}, nil
}

func (r *Reader) Schema() *arrow.Schema    { return r.schema }
func (r *Reader) Fields() []manifest.Field { return r.fields }

// Next accumulates up to batchSize rows and returns them as one record.
func (r *Reader) Next() (arrow.Record, error) {
	if r.done {
		return nil, io.EOF
	}
	held := 0
	for held < r.batchSize && r.rows.Next() {
		if err := r.rows.Scan(r.targets...); err != nil {
			return nil, fmt.Errorf("scan row: %w", err)
		}
		if err := r.appendRow(); err != nil {
			// The rows appended so far are discarded with the builder: a
			// partial batch is not a result.
			return nil, err
		}
		held++
	}
	if held < r.batchSize {
		// The result set is exhausted; report the driver's error if it had one.
		if err := r.rows.Err(); err != nil {
			return nil, fmt.Errorf("row iteration: %w", err)
		}
		r.done = true
	}
	if held == 0 {
		return nil, io.EOF
	}
	return r.rb.NewRecord(), nil
}

func (r *Reader) Close() error {
	r.rb.Release()
	return nil
}

// appendRow appends the scanned row. The Arrow (and Parquet) width follows
// the declared type, so a SMALLINT stays INT32 annotated INT(16) for the
// readers whose table says SMALLINT. A value outside the declared type's range
// is an error naming the column, never a conversion: int16(70000) is 4464, a
// different number, and nothing downstream could tell. SQLite lets a column
// hold any integer whatever its declared type, which is where such values
// come from; an UNSIGNED column given a negative number is the same case.
func (r *Reader) appendRow() error {
	for i, c := range r.cols {
		b := r.rb.Field(i)
		switch c.kind {
		case kindInt8, kindInt16, kindInt32, kindInt64:
			v := r.targets[i].(*sql.NullInt64)
			if !v.Valid {
				b.AppendNull()
				continue
			}
			if v.Int64 < c.lo || v.Int64 > c.hi {
				return outOfRange(c, strconv.FormatInt(v.Int64, 10))
			}
			switch c.kind {
			case kindInt8:
				b.(*array.Int8Builder).Append(int8(v.Int64)) // #nosec G115 -- v.Int64 is inside [c.lo, c.hi] = [MinInt8, MaxInt8] (integerType); the outOfRange return just above rejects anything else
			case kindInt16:
				b.(*array.Int16Builder).Append(int16(v.Int64)) // #nosec G115 -- v.Int64 is inside [c.lo, c.hi] = [MinInt16, MaxInt16] (integerType); the outOfRange return just above rejects anything else
			case kindInt32:
				b.(*array.Int32Builder).Append(int32(v.Int64)) // #nosec G115 -- v.Int64 is inside [c.lo, c.hi], at most [MinInt32, MaxInt32] for kindInt32 (integerType); the outOfRange return just above rejects anything else
			default:
				b.(*array.Int64Builder).Append(v.Int64)
			}
		case kindUint64:
			// Read as text: database/sql will not put a value above
			// MaxInt64 into an int64, and drivers hand UNSIGNED BIGINT over
			// as uint64 or its digits.
			v := r.targets[i].(*text)
			if !v.Valid {
				b.AppendNull()
				continue
			}
			u, err := strconv.ParseUint(strings.TrimSpace(v.String), 10, 64)
			if err != nil {
				return outOfRange(c, v.String)
			}
			b.(*array.Decimal128Builder).Append(decimal128.FromU64(u))
		case kindFloat32:
			v := r.targets[i].(*sql.NullFloat64)
			if !v.Valid {
				b.AppendNull()
			} else {
				b.(*array.Float32Builder).Append(float32(v.Float64))
			}
		case kindFloat64:
			v := r.targets[i].(*sql.NullFloat64)
			if !v.Valid {
				b.AppendNull()
			} else {
				b.(*array.Float64Builder).Append(v.Float64)
			}
		case kindBinary:
			v := r.targets[i].(*text)
			if !v.Valid {
				b.AppendNull()
			} else {
				b.(*array.BinaryBuilder).Append([]byte(v.String))
			}
		default: // kindString
			v := r.targets[i].(*text)
			if !v.Valid {
				b.AppendNull()
			} else {
				b.(*array.StringBuilder).Append(v.String)
			}
		}
	}
	return nil
}

func outOfRange(c column, v string) error {
	rng := "[0, 18446744073709551615]"
	if c.kind != kindUint64 {
		rng = fmt.Sprintf("[%d, %d]", c.lo, c.hi)
	}
	return fmt.Errorf("column %q: value %s does not fit %s, the range of its declared type %s; "+
		"the source holds a value its type does not allow, so the read is refused rather than "+
		"the value wrapped (declare the column a wider type, or cast it in the query)",
		c.name, v, rng, c.desc)
}

// text is the scan target for every column read as text. database/sql turns
// strings, bytes, numbers and times into a string and refuses anything else,
// and Sybase's driver (thda/tds) hands DECIMAL and NUMERIC over as its own
// tds.Num: every ASE table with a decimal column failed on its first row. A
// value that is an exact rational (tds.Num has Rat) is written at its
// column's scale, so 1234.50 keeps its cent; anything else that can say what
// it is, as its String.
type text struct {
	sql.NullString
	scale int // the column's decimal scale; -1 when it has none
}

func (t *text) Scan(src any) error {
	err := t.NullString.Scan(src)
	if err == nil {
		return nil
	}
	switch v := src.(type) {
	case interface{ Rat() big.Rat }:
		r := v.Rat()
		if t.scale >= 0 {
			t.String, t.Valid = r.FloatString(t.scale), true
		} else {
			t.String, t.Valid = r.RatString(), true
		}
		return nil
	case fmt.Stringer:
		t.String, t.Valid = v.String(), true
		return nil
	}
	return err
}
