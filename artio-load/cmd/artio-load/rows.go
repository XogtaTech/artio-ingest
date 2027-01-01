package main

import (
	"context"
	"fmt"
	"io"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"

	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/file"
)

// rowFile is a data file of the batch and how to open it where it is now.
type rowFile struct {
	path string
	open func(path string) (io.ReadCloser, error)
}

// sourceRows opens a file where the batch holds it: on this machine, or
// through the FileIO for its own scheme.
func sourceRows(ctx context.Context, props map[string]string) func(string) (io.ReadCloser, error) {
	return func(p string) (io.ReadCloser, error) {
		f, _, err := ice.OpenSource(ctx, props, p)
		return f, err
	}
}

// tableRows opens a file already in place, through the table's own FileIO.
func tableRows(ctx context.Context, h *ice.Handle) func(string) (io.ReadCloser, error) {
	return func(p string) (io.ReadCloser, error) { return h.OpenFile(ctx, p) }
}

// checkRows counts the rows of the files about to be committed, from their
// Parquet footers, and refuses the batch unless they are the rows the input
// manifest states. The contract's row-count rules were judged on that
// statement, which in a flow with no extract step is the sender's own.
func checkRows(stated int, files []rowFile) error {
	var found int64
	for _, f := range files {
		n, err := footerRows(f)
		if err != nil {
			return fmt.Errorf("count the rows of %s: %w", f.path, err)
		}
		found += n
	}
	if found != int64(stated) {
		return fmt.Errorf("ROW_COUNT_MISMATCH: the input manifest states %d rows and the files hold %d; "+
			"nothing was committed", stated, found)
	}
	fmt.Printf("artio-load: the files hold the %d rows the input manifest states\n", stated)
	return nil
}

// footerRows reads the footer alone: the data may be far larger than memory.
func footerRows(rf rowFile) (int64, error) {
	f, err := rf.open(rf.path)
	if err != nil {
		return 0, err
	}
	defer f.Close()
	r, ok := f.(parquet.ReaderAtSeeker)
	if !ok {
		return 0, fmt.Errorf("the store it is on cannot be read at an offset")
	}
	pq, err := file.NewParquetReader(r)
	if err != nil {
		return 0, err
	}
	return pq.NumRows(), nil
}
