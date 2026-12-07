package pgcopy

import (
	"bufio"
	"fmt"
	"io"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// Reader is the read stage for a COPY BINARY stream.
//
// The wire format is decoded here and nowhere else; validation, tokenization
// and the Parquet file are the pipeline's stages, shared with every other
// source. Before that split this package wrote its own Parquet file, which is
// why a snapshot extract silently skipped the protection a sql extract applied.
type Reader struct {
	br        *bufio.Reader
	cols      []Column
	kinds     []kind
	schema    *arrow.Schema
	fields    []manifest.Field
	rb        *array.RecordBuilder
	batchSize int
	fieldBuf  []byte
	row       int
	done      bool
}

// NewReader consumes the COPY header and prepares the builders.
func NewReader(r io.Reader, cols []Column, batchSize int) (*Reader, error) {
	if batchSize <= 0 {
		batchSize = 10000
	}
	kinds := make([]kind, len(cols))
	afields := make([]arrow.Field, len(cols))
	mfields := make([]manifest.Field, len(cols))
	for i, c := range cols {
		k, err := classify(c.PGType)
		if err != nil {
			return nil, fmt.Errorf("column %s: %w", c.Name, err)
		}
		kinds[i] = k
		afields[i] = arrow.Field{Name: c.Name, Type: arrowType(k), Nullable: true}
		mfields[i] = manifest.Field{Name: c.Name, Type: strings.ToLower(c.PGType), Nullable: true}
	}
	schema := arrow.NewSchema(afields, nil)

	br := bufio.NewReaderSize(r, 1<<20)
	if err := readHeader(br); err != nil {
		return nil, err
	}
	return &Reader{
		br: br, cols: cols, kinds: kinds, schema: schema, fields: mfields,
		rb:        array.NewRecordBuilder(memory.NewGoAllocator(), schema),
		batchSize: batchSize,
		fieldBuf:  make([]byte, 0, 64*1024),
	}, nil
}

func (r *Reader) Schema() *arrow.Schema    { return r.schema }
func (r *Reader) Fields() []manifest.Field { return r.fields }
func (r *Reader) Rows() int                { return r.row }

func (r *Reader) Next() (arrow.Record, error) {
	if r.done {
		return nil, io.EOF
	}
	held := 0
	for held < r.batchSize {
		nf, err := readInt16(r.br)
		if err != nil {
			return nil, fmt.Errorf("tuple header: %w", err)
		}
		if nf == -1 { // trailer
			r.done = true
			break
		}
		if int(nf) != len(r.cols) {
			return nil, fmt.Errorf("tuple has %d fields, expected %d", nf, len(r.cols))
		}
		for i := 0; i < len(r.cols); i++ {
			ln, err := readInt32(r.br)
			if err != nil {
				return nil, fmt.Errorf("field length: %w", err)
			}
			b := r.rb.Field(i)
			if ln == -1 {
				b.AppendNull()
				continue
			}
			if cap(r.fieldBuf) < int(ln) {
				r.fieldBuf = make([]byte, ln)
			}
			buf := r.fieldBuf[:ln]
			if _, err := io.ReadFull(r.br, buf); err != nil {
				return nil, fmt.Errorf("field bytes: %w", err)
			}
			if err := appendValue(b, r.kinds[i], buf); err != nil {
				return nil, fmt.Errorf("row %d column %s: %w",
					r.row+1, r.cols[i].Name, err)
			}
		}
		r.row++
		held++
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
