package fileextract

import (
	"context"
	"encoding/csv"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"errors"
	"github.com/hamba/avro/v2"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/avroguard"
)

// rowSource yields one row at a time as text, which is all a text file has.
//
// present distinguishes a key that was absent from one set to "". A JSONL
// object that omits a field and one that sets it empty say different things,
// and flattening them loses the only evidence that a field was never provided.
type rowSource interface {
	columns() []string
	next() (values []string, present []bool, err error)
	close() error
}

// Reader is the read stage for a file. Every column is text: a CSV has no
// declared types, and inferring them from a sample means a column of digits
// becomes an integer until the day a row arrives with a leading zero.
type Reader struct {
	src       rowSource
	schema    *arrow.Schema
	fields    []manifest.Field
	rb        *array.RecordBuilder
	batchSize int
	row       int64
	done      bool
}

// NewReader opens src and prepares to stream it as record batches.
func NewReader(src string, format Format, batchSize int, csvOpts CSVOptions) (*Reader, error) {
	if batchSize <= 0 {
		batchSize = BatchSize
	}
	var rs rowSource
	var err error
	switch format {
	case CSV:
		rs, err = newCSVSource(src, csvOpts)
	case JSONL:
		rs, err = newJSONLSource(src)
	case Avro:
		rs, err = newAvroSource(src)
	default:
		return nil, fmt.Errorf("fileextract: %q has no row reader", format)
	}
	if err != nil {
		return nil, err
	}
	return newReaderFrom(rs, batchSize)
}

func newReaderFrom(rs rowSource, batchSize int) (*Reader, error) {
	if batchSize <= 0 {
		batchSize = BatchSize
	}
	cols := rs.columns()
	afields := make([]arrow.Field, len(cols))
	mfields := make([]manifest.Field, len(cols))
	for i, c := range cols {
		afields[i] = arrow.Field{Name: c, Type: arrow.BinaryTypes.String, Nullable: true}
		mfields[i] = manifest.Field{Name: c, Type: "string", Nullable: true}
	}
	schema := arrow.NewSchema(afields, nil)
	return &Reader{
		src: rs, schema: schema, fields: mfields, batchSize: batchSize,
		rb: array.NewRecordBuilder(memory.NewGoAllocator(), schema),
	}, nil
}

func (r *Reader) Schema() *arrow.Schema    { return r.schema }
func (r *Reader) Fields() []manifest.Field { return r.fields }
func (r *Reader) Rows() int64              { return r.row }

func (r *Reader) Next() (arrow.Record, error) {
	if r.done {
		return nil, io.EOF
	}
	held := 0
	cols := r.src.columns()
	for held < r.batchSize {
		values, present, err := r.src.next()
		if err == io.EOF {
			r.done = true
			break
		}
		if err != nil {
			return nil, err
		}
		for i := range cols {
			b := r.rb.Field(i).(*array.StringBuilder)
			switch {
			case i >= len(values):
				b.AppendNull()
			case present != nil && !present[i]:
				b.AppendNull()
			default:
				b.Append(values[i])
			}
		}
		held++
		r.row++
	}
	if held == 0 {
		return nil, io.EOF
	}
	return r.rb.NewRecord(), nil
}

func (r *Reader) Close() error {
	r.rb.Release()
	return r.src.close()
}

// ── csv ───────────────────────────────────────────────────────────────

type csvSource struct {
	f    *os.File
	r    *csv.Reader
	cols []string
	line int64

	// pending holds the first row when it turned out to be data rather than a
	// header. It has to be read to learn the column count, and it cannot be
	// unread.
	pending []string
}

// CSVOptions describe how to read a delimited file.
//
// Files of this kind come off systems that were never built to be read by
// anything else — a nightly dump from a package with no export format worth
// the name — where a header row is a convention rather than a rule.
type CSVOptions struct {
	// NoHeader reads the first line as data. Columns are then named c1, c2 and
	// so on, positionally, and the contract's existing rename mapping is how
	// they get real names — the same mechanism that already fixes a badly
	// named header, rather than a second way of saying the same thing.
	NoHeader bool

	// Delimiter is the field separator. Zero means comma.
	Delimiter rune
}

func newCSVSource(path string, opts CSVOptions) (*csvSource, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	r := csv.NewReader(f)
	r.ReuseRecord = true
	r.FieldsPerRecord = -1 // ragged rows are handled per row, not refused up front
	if opts.Delimiter != 0 {
		r.Comma = opts.Delimiter
	}

	first, err := r.Read()
	if err != nil {
		f.Close()
		if opts.NoHeader {
			return nil, fmt.Errorf("read first row: %w", err)
		}
		return nil, fmt.Errorf("read header: %w", err)
	}

	if !opts.NoHeader {
		return &csvSource{f: f, r: r, cols: append([]string(nil), first...)}, nil
	}

	// The first row is data and must still be returned. ReuseRecord means the
	// reader owns that slice and overwrites it on the next Read, so it is
	// copied before being held.
	cols := make([]string, len(first))
	for i := range cols {
		cols[i] = fmt.Sprintf("c%d", i+1)
	}
	return &csvSource{f: f, r: r, cols: cols,
		pending: append([]string(nil), first...)}, nil
}

func (c *csvSource) columns() []string { return c.cols }
func (c *csvSource) close() error      { return c.f.Close() }

func (c *csvSource) next() ([]string, []bool, error) {
	if c.pending != nil {
		rec := c.pending
		c.pending = nil
		c.line++
		return rec, nil, nil
	}
	rec, err := c.r.Read()
	if err == io.EOF {
		return nil, nil, io.EOF
	}
	if err != nil {
		return nil, nil, fmt.Errorf("row %d: %w", c.line+2, err)
	}
	c.line++
	return rec, nil, nil
}

// ── jsonl ─────────────────────────────────────────────────────────────

type jsonlSource struct {
	f    *os.File
	dec  *json.Decoder
	cols []string
	row  int64
}

func newJSONLSource(path string) (*jsonlSource, error) {
	// Two passes. The first settles the column set, because a JSONL file is not
	// obliged to give every object the same keys and a Parquet file is obliged
	// to have one schema. Taking the columns from the first line alone would
	// silently drop every field that appears later.
	cols, err := jsonlColumns(path)
	if err != nil {
		return nil, err
	}
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	return &jsonlSource{f: f, dec: json.NewDecoder(f), cols: cols}, nil
}

func (j *jsonlSource) columns() []string { return j.cols }
func (j *jsonlSource) close() error      { return j.f.Close() }

func (j *jsonlSource) next() ([]string, []bool, error) {
	var obj map[string]any
	if err := j.dec.Decode(&obj); err == io.EOF {
		return nil, nil, io.EOF
	} else if err != nil {
		return nil, nil, fmt.Errorf("row %d: %w", j.row+1, err)
	}
	j.row++
	values := make([]string, len(j.cols))
	present := make([]bool, len(j.cols))
	for i, c := range j.cols {
		if v, ok := obj[c]; ok && v != nil {
			values[i] = scalar(v)
			present[i] = true
		}
	}
	return values, present, nil
}

// ── avro ──────────────────────────────────────────────────────────────

type avroSource struct {
	f     *os.File
	dec   *avroguard.Decoder
	cols  []string
	first map[string]any
}

// avroLimits bounds what one feed file may make the reader do.
//
// The hamba/avro import resolves to the XogtaTech fork
// (github.com/xogtatech/avro/v2 v2.31.0-artio.1, a replace in go.mod), which
// fixes GO-2026-5046 (CPU exhaustion), GO-2026-5047 (integer overflow) and
// GO-2026-5048 (unbounded map allocation). Its container reader still
// allocates whatever block size a file declares, so avroguard owns the
// container framing and walks every datum against the schema, within these
// bounds, before hamba decodes it. See github.com/xogtatech/avroguard for
// which check answers which advisory.
//
// A value is capped at 8 MiB (a feed column, not a blob store) and a block at
// 64 MiB decompressed; Avro writers cut blocks at 16 KiB to 1 MiB. The file
// as a whole is unbounded: it is streamed a block at a time.
var avroLimits = avroguard.Limits{
	MaxValueBytes: 8 << 20,
	MaxBlockBytes: 64 << 20,
	MaxItems:      1 << 22,
}

// refuseUnboundedTypes rejects a schema that reaches the unbounded decoder.
//
// The extracts this reads are tabular: records of scalars, sometimes a union
// with null, occasionally an array. A map is not something a column of a bank
// feed is, so refusing one costs nothing here. avroguard bounds maps too; this
// keeps the vulnerable decoder out of reach even if that bound were wrong,
// because the file arrives from outside and the process runs beside the
// sources.
func refuseUnboundedTypes(s avro.Schema, depth int) error {
	if depth > 64 {
		return errors.New("avro schema nests deeper than 64 levels")
	}
	switch t := s.(type) {
	case *avro.MapSchema:
		return errors.New("avro map types are not accepted: the decoder does " +
			"not bound them (GO-2026-5048), and a tabular extract has no use for one")
	case *avro.RecordSchema:
		for _, f := range t.Fields() {
			if err := refuseUnboundedTypes(f.Type(), depth+1); err != nil {
				return fmt.Errorf("field %s: %w", f.Name(), err)
			}
		}
	case *avro.ArraySchema:
		return refuseUnboundedTypes(t.Items(), depth+1)
	case *avro.UnionSchema:
		for _, u := range t.Types() {
			if err := refuseUnboundedTypes(u, depth+1); err != nil {
				return err
			}
		}
	}
	return nil
}

func newAvroSource(path string) (*avroSource, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	dec, err := avroguard.NewDecoder(f, avroLimits)
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("open avro: %w", err)
	}
	// The header's schema is parsed before any record is read, so this is
	// decided before the first byte of data reaches a decoder.
	if err := refuseUnboundedTypes(dec.Schema(), 0); err != nil {
		dec.Close()
		f.Close()
		return nil, fmt.Errorf("open avro: %w", err)
	}
	a := &avroSource{f: f, dec: dec}
	// Avro carries its schema, so the first record settles the columns and
	// every later one has the same shape by construction. It has to be held
	// rather than discarded, or the file would lose its first row.
	if dec.HasNext() {
		var rec map[string]any
		if err := dec.Decode(&rec); err != nil {
			dec.Close()
			f.Close()
			return nil, fmt.Errorf("decode avro: %w", err)
		}
		for k := range rec {
			a.cols = append(a.cols, k)
		}
		sort.Strings(a.cols)
		a.first = rec
	}
	return a, nil
}

func (a *avroSource) columns() []string { return a.cols }
func (a *avroSource) close() error {
	a.dec.Close()
	return a.f.Close()
}

func (a *avroSource) next() ([]string, []bool, error) {
	var rec map[string]any
	if a.first != nil {
		rec, a.first = a.first, nil
	} else {
		if !a.dec.HasNext() {
			if err := a.dec.Error(); err != nil {
				return nil, nil, fmt.Errorf("decode avro: %w", err)
			}
			return nil, nil, io.EOF
		}
		if err := a.dec.Decode(&rec); err != nil {
			return nil, nil, fmt.Errorf("decode avro: %w", err)
		}
	}
	values := make([]string, len(a.cols))
	present := make([]bool, len(a.cols))
	for i, c := range a.cols {
		if v, ok := rec[c]; ok && v != nil {
			values[i] = scalar(v)
			present[i] = true
		}
	}
	return values, present, nil
}

// ── parquet ───────────────────────────────────────────────────────────

// ParquetReader streams an existing Parquet file's own batches, keeping its
// types rather than flattening them to text.
//
// Used when a Parquet source has stages to run: the copy that passthrough
// normally does would carry a protected column through untouched, so a
// contract declaring protection has to be read and rewritten instead.
type ParquetReader struct {
	f      *os.File
	pf     *file.Reader
	rr     pqarrow.RecordReader
	schema *arrow.Schema
	fields []manifest.Field
	rows   int64
}

func NewParquetReader(path string, batchSize int64) (*ParquetReader, error) {
	if batchSize <= 0 {
		batchSize = int64(BatchSize)
	}
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	pf, err := file.NewParquetReader(f)
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("read %s: %w", path, err)
	}
	rdr, err := pqarrow.NewFileReader(pf,
		pqarrow.ArrowReadProperties{BatchSize: batchSize}, memory.DefaultAllocator)
	if err != nil {
		pf.Close()
		f.Close()
		return nil, err
	}
	schema, err := rdr.Schema()
	if err != nil {
		pf.Close()
		f.Close()
		return nil, err
	}
	// A context, not nil: arrow-go reads the selected columns concurrently
	// under an errgroup, which panics on a nil parent ("cannot create context
	// from nil parent"). Every Parquet source with a protected column comes
	// through here; one with none is copied and never did.
	rr, err := rdr.GetRecordReader(context.Background(), nil, nil)
	if err != nil {
		pf.Close()
		f.Close()
		return nil, err
	}
	fields := make([]manifest.Field, 0, len(schema.Fields()))
	for _, fl := range schema.Fields() {
		fields = append(fields, manifest.Field{
			Name: fl.Name, Type: fl.Type.String(), Nullable: fl.Nullable})
	}
	return &ParquetReader{f: f, pf: pf, rr: rr, schema: schema, fields: fields}, nil
}

func (p *ParquetReader) Schema() *arrow.Schema    { return p.schema }
func (p *ParquetReader) Fields() []manifest.Field { return p.fields }
func (p *ParquetReader) Rows() int64              { return p.rows }

func (p *ParquetReader) Next() (arrow.Record, error) {
	if !p.rr.Next() {
		if err := p.rr.Err(); err != nil {
			return nil, err
		}
		return nil, io.EOF
	}
	rec := p.rr.Record()
	p.rows += rec.NumRows()
	return rec, nil
}

func (p *ParquetReader) Close() error {
	p.rr.Release()
	p.pf.Close()
	return p.f.Close()
}
