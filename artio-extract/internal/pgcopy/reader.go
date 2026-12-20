package pgcopy

import (
	"bufio"
	"database/sql"
	"database/sql/driver"
	"encoding/binary"
	"errors"
	"fmt"
	"io"

	"github.com/jackc/pgx/v5/pgtype"
)

// Rows reads a binary COPY stream one tuple at a time. It is a
// sqlextract.RowSource: Next, Scan and Err behave as *sql.Rows's do, and Scan
// hands each destination what database/sql would have handed it.
//
// Every failure — a truncated stream, a malformed tuple, a value that will not
// decode — ends the iteration and is reported by Err. Rows never waits on
// anything but the reader it was given, so a caller that stops reading (on its
// own error or this one) must unblock the writer at the other end itself; cmd's
// bulkRead does, by closing the pipe with the error.
type Rows struct {
	br     *bufio.Reader
	cols   []Column
	fns    []valueFunc
	vals   []driver.Value
	buf    []byte
	row    int
	err    error
	done   bool
	header bool
}

// NewRows reads a COPY (FORMAT binary) stream of the given columns, as
// described by the server. The header is read on the first Next, so building
// one never blocks.
func NewRows(r io.Reader, cols []Column) *Rows {
	return &Rows{
		br:   bufio.NewReaderSize(r, 1<<20),
		cols: cols,
		fns:  valueFuncs(pgtype.NewMap(), cols),
		vals: make([]driver.Value, len(cols)),
		buf:  make([]byte, 0, 64*1024),
	}
}

// Rows is how many tuples have been read.
func (r *Rows) Rows() int { return r.row }

// Err is the error that ended the iteration, or nil at a clean trailer.
func (r *Rows) Err() error { return r.err }

func (r *Rows) fail(err error) bool {
	r.err = err
	r.done = true
	return false
}

// Next reads the next tuple. It returns false at the trailer and on any error.
func (r *Rows) Next() bool {
	if r.done {
		return false
	}
	if !r.header {
		if err := readHeader(r.br); err != nil {
			return r.fail(err)
		}
		r.header = true
	}
	nf, err := readInt16(r.br)
	if err != nil {
		return r.fail(fmt.Errorf("copy stream ended before its trailer (after %d rows): %w",
			r.row, unexpected(err)))
	}
	if nf == -1 { // trailer
		r.done = true
		return false
	}
	if int(nf) != len(r.cols) {
		return r.fail(fmt.Errorf("row %d has %d fields, expected %d", r.row+1, nf, len(r.cols)))
	}
	for i := range r.cols {
		ln, err := readInt32(r.br)
		if err != nil {
			return r.fail(fmt.Errorf("row %d column %s: field length: %w",
				r.row+1, r.cols[i].Name, unexpected(err)))
		}
		if ln == -1 {
			r.vals[i] = nil
			continue
		}
		if ln < 0 {
			return r.fail(fmt.Errorf("row %d column %s: field length %d",
				r.row+1, r.cols[i].Name, ln))
		}
		if cap(r.buf) < int(ln) {
			r.buf = make([]byte, ln)
		}
		b := r.buf[:ln]
		if _, err := io.ReadFull(r.br, b); err != nil {
			return r.fail(fmt.Errorf("row %d column %s: field bytes: %w",
				r.row+1, r.cols[i].Name, unexpected(err)))
		}
		v, err := r.fns[i](b)
		if err != nil {
			return r.fail(fmt.Errorf("row %d column %s (type OID %d): %w",
				r.row+1, r.cols[i].Name, r.cols[i].OID, err))
		}
		// The buffer is reused for the next field, so no value may refer to
		// it: a text column's string is a copy, and pgx's bytea scan copies.
		r.vals[i] = v
	}
	r.row++
	return true
}

// Scan assigns the current tuple to dest, one sql.Scanner per column — the
// scan targets sqlextract's reader uses.
func (r *Rows) Scan(dest ...any) error {
	if len(dest) != len(r.vals) {
		return fmt.Errorf("scan: %d destinations for %d columns", len(dest), len(r.vals))
	}
	for i, d := range dest {
		s, ok := d.(sql.Scanner)
		if !ok {
			return fmt.Errorf("scan column %s: destination %T is not a sql.Scanner", r.cols[i].Name, d)
		}
		if err := s.Scan(r.vals[i]); err != nil {
			return fmt.Errorf("scan column %s: %w", r.cols[i].Name, err)
		}
	}
	return nil
}

// A stream that stops mid-tuple is truncated, not finished.
func unexpected(err error) error {
	if errors.Is(err, io.EOF) {
		return io.ErrUnexpectedEOF
	}
	return err
}

// ── protocol framing ──────────────────────────────────────────────────

var signature = []byte("PGCOPY\n\xff\r\n\x00")

func readHeader(r io.Reader) error {
	sig := make([]byte, len(signature))
	if _, err := io.ReadFull(r, sig); err != nil {
		return fmt.Errorf("copy signature: %w", unexpected(err))
	}
	for i := range signature {
		if sig[i] != signature[i] {
			return fmt.Errorf("not a PG binary COPY stream (bad signature)")
		}
	}
	flags, err := readInt32(r)
	if err != nil {
		return fmt.Errorf("copy header flags: %w", unexpected(err))
	}
	if flags&(1<<16) != 0 {
		return fmt.Errorf("COPY stream has OIDs (unsupported)")
	}
	extLen, err := readInt32(r)
	if err != nil {
		return fmt.Errorf("copy header extension: %w", unexpected(err))
	}
	if extLen < 0 {
		return fmt.Errorf("copy header extension length %d", extLen)
	}
	if extLen > 0 {
		if _, err := io.CopyN(io.Discard, r, int64(extLen)); err != nil {
			return fmt.Errorf("copy header extension: %w", unexpected(err))
		}
	}
	return nil
}

func readInt16(r io.Reader) (int16, error) {
	var b [2]byte
	if _, err := io.ReadFull(r, b[:]); err != nil {
		return 0, err
	}
	return int16(binary.BigEndian.Uint16(b[:])), nil // #nosec G115 -- PostgreSQL binary COPY integers are big-endian two's complement; this reinterpretation is the decoding
}

func readInt32(r io.Reader) (int32, error) {
	var b [4]byte
	if _, err := io.ReadFull(r, b[:]); err != nil {
		return 0, err
	}
	return int32(binary.BigEndian.Uint32(b[:])), nil // #nosec G115 -- PostgreSQL binary COPY integers are big-endian two's complement; this reinterpretation is the decoding
}
