package pipeline

import (
	"fmt"
	"os"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// ParquetWriter is the write stage: the only place in this binary that creates
// a Parquet file.
//
// Compression is Snappy everywhere, which was already true in all four of the
// writers this replaces — but it was true four times, and a fifth source would
// have had to remember.
type ParquetWriter struct {
	path string
	f    *os.File
	fw   *pqarrow.FileWriter
}

// NewParquetWriter creates the output file.
func NewParquetWriter(path string, schema *arrow.Schema) (*ParquetWriter, error) {
	f, err := createPrivate(path)
	if err != nil {
		return nil, err
	}
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, f, props, pqarrow.DefaultWriterProps())
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("parquet writer: %w", err)
	}
	return &ParquetWriter{path: path, f: f, fw: fw}, nil
}

// Write appends one batch. An empty batch is skipped rather than written: a
// row group with no rows is not useful and some readers dislike it.
func (w *ParquetWriter) Write(rec arrow.Record) error {
	if rec.NumRows() == 0 {
		return nil
	}
	return w.fw.Write(rec)
}

// Close finalizes the file. Safe to call twice, because Run closes on the
// error path and again on the success path.
//
// Only the Parquet writer is closed: it owns the file handle and closes it
// too, so closing the handle here as well reports "file already closed" on
// every successful run.
func (w *ParquetWriter) Close() error {
	if w.fw == nil {
		return nil
	}
	err := w.fw.Close()
	w.fw = nil
	return err
}

// Path is where the file was written.
func (w *ParquetWriter) Path() string { return w.path }
