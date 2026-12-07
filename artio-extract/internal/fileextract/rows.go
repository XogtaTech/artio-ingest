package fileextract

import (
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// RowSource is a source of text rows from outside this package: an
// artio-connect connector, whose Source has exactly this shape. Every value
// is text and present[i] false means absent (a NULL downstream), the same two
// rules the file readers follow. The end is io.EOF itself, unwrapped, which
// the contract guarantees and Reader.Next relies on (err == io.EOF).
type RowSource interface {
	Columns() []string
	Next() (values []string, present []bool, err error)
	Close() error
}

// exported adapts a RowSource to the readers' own interface.
type exported struct{ RowSource }

func (e exported) columns() []string               { return e.Columns() }
func (e exported) next() ([]string, []bool, error) { return e.Next() }
func (e exported) close() error                    { return e.Close() }

// NewRowReader streams rs as record batches, every column a nullable string.
func NewRowReader(rs RowSource, batchSize int) *Reader {
	r, _ := newReaderFrom(exported{rs}, batchSize)
	return r
}

// ConvertRows writes rs through the stages to dst, as ConvertSharded does
// for a file. It closes rs. wrap, when given, wraps the reader first: the
// added columns (schema.added) ride on it, as they do on a table's reader.
func ConvertRows(rs RowSource, dst string, shardBytes int64, stages []pipeline.Transform, batchRows int,
	wrap func(pipeline.Reader) (pipeline.Reader, error)) (*Result, error) {
	r := NewRowReader(rs, batchRows)
	defer r.Close()
	var src pipeline.Reader = r
	if wrap != nil {
		var err error
		if src, err = wrap(r); err != nil {
			return nil, err
		}
	}
	sink, _, err := pipeline.SinkForOutput(dst)
	if err != nil {
		return nil, err
	}
	w := pipeline.NewShardedWriter(sink, src.Schema(), shardBytes)
	rows, err := pipeline.Run(src, stages, w)
	if err != nil {
		return nil, err
	}
	return &Result{Rows: rows, Columns: r.src.columns(), Shards: w.Shards()}, nil
}
