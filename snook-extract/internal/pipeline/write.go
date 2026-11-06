package pipeline

import (
	"bufio"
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
	buf  *bufio.Writer
	fw   *pqarrow.FileWriter
}

// NewParquetWriter creates the output file.
func NewParquetWriter(path string, schema *arrow.Schema) (*ParquetWriter, error) {
	f, err := createPrivate(path)
	if err != nil {
		return nil, err
	}
	// Buffered: Parquet writes in small pieces, and unbuffered that is a write
	// syscall each. See writeBuffer in shard.go for what it measured.
	buf := bufio.NewWriterSize(f, writeBuffer)
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, buf, props, pqarrow.DefaultWriterProps())
	if err != nil {
		f.Close()
		return nil, fmt.Errorf("parquet writer: %w", err)
	}
	return &ParquetWriter{path: path, f: f, buf: buf, fw: fw}, nil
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
// The Parquet writer no longer holds the file: it writes through a buffer, so
// what it closes is the buffer's far side and the file is this type's to
// flush and close. Flush first, or the tail of the footer never reaches the
// disk and the file is unreadable.
func (w *ParquetWriter) Close() error {
	if w.fw == nil {
		return nil
	}
	err := w.fw.Close()
	w.fw = nil
	if ferr := w.buf.Flush(); err == nil {
		err = ferr
	}
	if cerr := w.f.Close(); err == nil {
		err = cerr
	}
	return err
}

// Path is where the file was written.
func (w *ParquetWriter) Path() string { return w.path }
