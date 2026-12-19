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

// WriterProperties is how every Parquet file the extract writes is encoded:
// Snappy, data page v1, and format version 1.0 in the footer.
//
// The version is the one that matters to an older reader. arrow-go's default
// (2.6) records version 2 in the file footer, and Impala 4.0 — the Impala of
// Cloudera CDP 7.1.9 — refuses such a file outright ("is of an unsupported
// version. file version: 2") before reading a page. Version 1.0 is what
// parquet-mr itself writes, and it costs nothing here: every type the extract
// produces (integers with their width annotations, float, double, string,
// binary, date, decimal, microsecond timestamps) is expressible in it, and
// Iceberg reads the same logical types either way.
func WriterProperties() *parquet.WriterProperties {
	return parquet.NewWriterProperties(
		parquet.WithCompression(compress.Codecs.Snappy),
		parquet.WithVersion(parquet.V1_0),
		parquet.WithDataPageVersion(parquet.DataPageV1),
	)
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
	fw, err := pqarrow.NewFileWriter(schema, buf, WriterProperties(), pqarrow.DefaultWriterProps())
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
