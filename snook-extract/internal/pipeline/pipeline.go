// Package pipeline is the shape of an extract: parse, read, validate,
// tokenize, write.
//
// Each stage is separate and does one thing, and only the reader knows what
// the source was. That is the correction to how this grew: sqlextract, pgcopy,
// fileextract and snook-decode each read *and* wrote, so there were four
// Parquet writers and four places for every cross-cutting concern to be
// threaded through — renames, drops, computed columns, data quality, and then
// tokenization. Four chances to wire something into three of them.
//
// With one write stage, a new source is a Reader and nothing else, and a new
// concern is a Transform wired in once.
//
// The order is load-bearing:
//
//	parse     the contract says which columns are checked and protected
//	read      rows arrive with the source's own types
//	validate  the checks see the real values, before anything alters them
//	tokenize  protection is applied in memory, ahead of the writer
//	write     Parquet, already protected — §4.1's "never on disk" is this
//	          stage never receiving cleartext for a protected column
//
// Validating after tokenization would check the ciphertext. Tokenizing after
// the write would protect the copy that leaves and leave the copy that stays.
package pipeline

import (
	"errors"
	"fmt"
	"io"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/XogtaTech/snook-extract/internal/manifest"
)

// Reader produces record batches from one source. Implementations are the only
// place that knows whether this was a database, a CSV or a mainframe dataset.
type Reader interface {
	// Schema is the Arrow schema of every batch Next returns.
	Schema() *arrow.Schema
	// Fields describes the same columns for the manifest, carrying the source's
	// own type names rather than Arrow's.
	Fields() []manifest.Field
	// Next returns the next batch, or io.EOF when there are none. The batch is
	// owned by the caller until it calls Next again.
	Next() (arrow.Record, error)
	// Close releases the source.
	Close() error
}

// Transform rewrites a batch on its way past. Returning the batch unchanged is
// normal: a validate stage inspects without altering.
type Transform interface {
	// Name appears in errors, so a failure says which stage refused.
	Name() string
	Apply(arrow.Record) (arrow.Record, error)
}

// Checker is an optional capability of a Transform: a stage that can reject a
// schema before any row is read.
//
// Worth doing separately from Apply because the interesting refusals are
// structural — a protected column the source does not produce, or one that is
// not text — and finding those after reading a million rows, having already
// touched the source, is finding them too late.
type Checker interface {
	Check(*arrow.Schema) error
}

// Writer consumes batches. One implementation, one Parquet file.
type Writer interface {
	Write(arrow.Record) error
	Close() error
}

// RunSerial is the straight-line pipeline: each batch read, transformed and
// written before the next one is asked for.
//
// Run replaced it and overlaps the three stages instead. This is kept because
// it is the reference the overlapped path is checked against —
// TestOverlappedWritesExactlyWhatSerialWrites asserts the two produce identical
// shards, digest for digest, and a concurrency bug that quietly reordered or
// dropped a batch would have nothing to fail against without it.
//
// A failure anywhere stops immediately and closes the writer. A partially
// written file is left behind on purpose rather than deleted: the run failed,
// the manifest is not finalized, and nothing downstream will reference a file
// no manifest describes — whereas a delete that itself fails would leave a
// file nobody expects and no record of why.
func RunSerial(r Reader, transforms []Transform, w Writer) (int64, error) {
	// Structural refusals first, before the source is touched.
	for _, t := range transforms {
		c, ok := t.(Checker)
		if !ok {
			continue
		}
		if err := c.Check(r.Schema()); err != nil {
			_ = w.Close()
			return 0, fmt.Errorf("%s: %w", t.Name(), err)
		}
	}

	var rows int64
	for {
		batch, err := r.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			_ = w.Close()
			return rows, fmt.Errorf("read: %w", err)
		}
		for _, t := range transforms {
			batch, err = t.Apply(batch)
			if err != nil {
				_ = w.Close()
				return rows, fmt.Errorf("%s: %w", t.Name(), err)
			}
		}
		if err := w.Write(batch); err != nil {
			_ = w.Close()
			return rows, fmt.Errorf("write: %w", err)
		}
		rows += batch.NumRows()
	}
	if err := w.Close(); err != nil {
		return rows, fmt.Errorf("write: %w", err)
	}
	return rows, nil
}
