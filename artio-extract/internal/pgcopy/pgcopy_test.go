package pgcopy

import (
	"bytes"
	"database/sql"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5/pgtype"
)

// stream builds a binary COPY payload. Each row is a list of fields; a nil
// field is SQL NULL.
func stream(rows ...[][]byte) []byte {
	var b bytes.Buffer
	b.Write(signature)
	binary.Write(&b, binary.BigEndian, int32(0)) // flags
	binary.Write(&b, binary.BigEndian, int32(0)) // header extension length
	for _, r := range rows {
		binary.Write(&b, binary.BigEndian, int16(len(r)))
		for _, f := range r {
			if f == nil {
				binary.Write(&b, binary.BigEndian, int32(-1))
				continue
			}
			binary.Write(&b, binary.BigEndian, int32(len(f)))
			b.Write(f)
		}
	}
	binary.Write(&b, binary.BigEndian, int16(-1)) // trailer
	return b.Bytes()
}

func be16(v int16) []byte { return binary.BigEndian.AppendUint16(nil, uint16(v)) }
func be32(v int32) []byte { return binary.BigEndian.AppendUint32(nil, uint32(v)) }
func be64(v int64) []byte { return binary.BigEndian.AppendUint64(nil, uint64(v)) }

// The values each native type decodes to are the ones pgx's database/sql
// driver returns for the same binary field, so the scan targets sqlextract
// uses come out the same: an integer as an integer, everything else through
// database/sql's own string conversion.
func TestRowsDecodeNativeLikeTheDriver(t *testing.T) {
	ts := time.Date(2024, 1, 2, 3, 4, 5, 123456000, time.UTC)
	pgEpoch := time.Date(2000, 1, 1, 0, 0, 0, 0, time.UTC)
	us := ts.Sub(pgEpoch).Microseconds()
	days := int32(ts.Sub(pgEpoch).Hours() / 24)

	cols := []Column{
		{Name: "i2", OID: pgtype.Int2OID},
		{Name: "i4", OID: pgtype.Int4OID},
		{Name: "i8", OID: pgtype.Int8OID},
		{Name: "f4", OID: pgtype.Float4OID},
		{Name: "f8", OID: pgtype.Float8OID},
		{Name: "b", OID: pgtype.BoolOID},
		{Name: "by", OID: pgtype.ByteaOID},
		{Name: "d", OID: pgtype.DateOID},
		{Name: "ts", OID: pgtype.TimestampOID},
		{Name: "o", OID: pgtype.OIDOID},
		{Name: "iv", OID: pgtype.IntervalOID, Output: "interval_out"},
		{Name: "arr", OID: pgtype.Int4ArrayOID, Output: "array_out"},
	}
	data := stream(
		[][]byte{be16(-5), be32(42), be64(1 << 40), be32(int32(math.Float32bits(1.5))),
			be64(int64(math.Float64bits(2.25))), {1}, {0xde, 0xad}, be32(days), be64(us),
			be32(7), []byte("1 day 02:03:04"), []byte("{1,2,3}")},
		[][]byte{nil, nil, nil, nil, nil, {0}, nil, nil, nil, nil, nil, nil},
	)
	r := NewRows(bytes.NewReader(data), cols)

	var (
		i2, i4, i8 sql.NullInt64
		f4, f8     sql.NullFloat64
		b, by, d   sql.NullString
		tss, o     sql.NullString
		iv, arr    sql.NullString
	)
	dest := []any{&i2, &i4, &i8, &f4, &f8, &b, &by, &d, &tss, &o, &iv, &arr}

	if !r.Next() {
		t.Fatalf("first row: %v", r.Err())
	}
	if err := r.Scan(dest...); err != nil {
		t.Fatal(err)
	}
	got := []any{i2.Int64, i4.Int64, i8.Int64, f4.Float64, f8.Float64, b.String, by.String,
		d.String, tss.String, o.String, iv.String, arr.String}
	want := []any{int64(-5), int64(42), int64(1 << 40), 1.5, 2.25, "true", "\xde\xad",
		"2024-01-02T00:00:00Z", "2024-01-02T03:04:05.123456Z", "7", "1 day 02:03:04", "{1,2,3}"}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("column %s: got %#v want %#v", cols[i].Name, got[i], want[i])
		}
	}

	if !r.Next() {
		t.Fatalf("second row: %v", r.Err())
	}
	if err := r.Scan(dest...); err != nil {
		t.Fatal(err)
	}
	if i2.Valid || i8.Valid || f4.Valid || by.Valid || d.Valid || iv.Valid || arr.Valid {
		t.Error("NULL decoded as a value")
	}
	if !b.Valid || b.String != "false" {
		t.Errorf("bool false: %+v", b)
	}

	if r.Next() {
		t.Fatal("read past the trailer")
	}
	if err := r.Err(); err != nil {
		t.Fatalf("clean trailer reported %v", err)
	}
	if r.Rows() != 2 {
		t.Fatalf("rows = %d", r.Rows())
	}
}

// Every malformed stream ends the iteration with an error that says what was
// wrong and where — never with a silent stop, and never by waiting for more.
func TestRowsMalformedStreams(t *testing.T) {
	cols := []Column{{Name: "id", OID: pgtype.Int4OID}, {Name: "s", OID: pgtype.TextOID}}
	good := stream([][]byte{be32(1), []byte("a")})
	header := len(signature) + 8

	cases := []struct {
		name string
		data []byte
		want string
	}{
		{"bad signature", []byte("NOTACOPYSTREAMXXXXXX"), "bad signature"},
		{"empty", nil, "copy signature"},
		{"no trailer", good[:len(good)-2], "ended before its trailer"},
		{"cut mid-field", good[:header+2+4+2], "field bytes"},
		{"cut mid-length", good[:header+2+2], "field length"},
		{"wrong field count", stream([][]byte{be32(1)}), "has 1 fields, expected 2"},
		{"bad int4 width", stream([][]byte{be16(1), []byte("a")}), "column id"},
		{"negative length", func() []byte {
			b := append([]byte{}, good[:header]...)
			b = append(b, be16(2)...)
			return append(b, be32(-7)...)
		}(), "field length -7"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			r := NewRows(bytes.NewReader(c.data), cols)
			for r.Next() {
			}
			err := r.Err()
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err = %v, want it to mention %q", err, c.want)
			}
			if r.Next() {
				t.Fatal("Next after an error")
			}
		})
	}
}

// A truncated stream is io.ErrUnexpectedEOF, not EOF: a caller must not be
// able to mistake it for the end of the table.
func TestRowsTruncationIsUnexpected(t *testing.T) {
	cols := []Column{{Name: "id", OID: pgtype.Int4OID}}
	good := stream([][]byte{be32(1)})
	r := NewRows(bytes.NewReader(good[:len(good)-3]), cols)
	for r.Next() {
	}
	if !errors.Is(r.Err(), io.ErrUnexpectedEOF) {
		t.Fatalf("err = %v", r.Err())
	}
}

// The writer's error reaches the reader: a COPY that fails mid-stream closes
// the pipe with its error, and that is what the iteration reports.
func TestRowsReportTheWritersError(t *testing.T) {
	cols := []Column{{Name: "id", OID: pgtype.Int4OID}}
	pr, pw := io.Pipe()
	boom := errors.New("ERROR: division by zero")
	go func() {
		full := stream([][]byte{be32(1)}, [][]byte{be32(2)})
		pw.Write(full[:len(full)-8])
		pw.CloseWithError(boom)
	}()
	r := NewRows(pr, cols)
	n := 0
	for r.Next() {
		n++
	}
	if !errors.Is(r.Err(), boom) {
		t.Fatalf("err = %v, want the writer's", r.Err())
	}
	if n != 1 {
		t.Fatalf("rows before the failure = %d", n)
	}
}

func TestScanRefusesWhatIsNotAScanner(t *testing.T) {
	r := NewRows(bytes.NewReader(stream([][]byte{be32(1)})), []Column{{Name: "id", OID: pgtype.Int4OID}})
	if !r.Next() {
		t.Fatal(r.Err())
	}
	var x int64
	if err := r.Scan(&x); err == nil || !strings.Contains(err.Error(), "not a sql.Scanner") {
		t.Fatalf("err = %v", err)
	}
	if err := r.Scan(); err == nil {
		t.Fatal("wrong destination count accepted")
	}
}

func TestCopySQL(t *testing.T) {
	got, err := CopySQL("SELECT a, b, c FROM t", []Column{
		{Name: "a", OID: pgtype.Int4OID},
		{Name: "b", OID: pgtype.IntervalOID, Output: "interval_out"},
		{Name: "a", OID: pgtype.Int4ArrayOID, Output: "array_out"},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := "COPY (SELECT artio_extract_b.c1, " +
		"pg_catalog.textin(interval_out(artio_extract_b.c2)), " +
		"pg_catalog.textin(array_out(artio_extract_b.c3)) " +
		"FROM (SELECT a, b, c FROM t) artio_extract_b(c1, c2, c3)) TO STDOUT (FORMAT binary)"
	if got != want {
		t.Fatalf("got  %s\nwant %s", got, want)
	}

	// A type the catalog gave no output function for is refused by name.
	_, err = CopySQL("SELECT x FROM t", []Column{{Name: "x", OID: 999999}})
	if err == nil || !strings.Contains(err.Error(), "column x") || !strings.Contains(err.Error(), "999999") {
		t.Fatalf("err = %v", err)
	}
	if _, err := CopySQL("SELECT", nil); err == nil {
		t.Fatal("no columns accepted")
	}
}

func TestReadHeaderSignature(t *testing.T) {
	var b bytes.Buffer
	b.Write(signature)
	binary.Write(&b, binary.BigEndian, int32(0)) // flags
	binary.Write(&b, binary.BigEndian, int32(0)) // ext len
	if err := readHeader(&b); err != nil {
		t.Fatalf("valid header rejected: %v", err)
	}
	if err := readHeader(bytes.NewBufferString("NOTACOPYSTREAMXXXX")); err == nil {
		t.Fatal("bad signature accepted")
	}
	var oids bytes.Buffer
	oids.Write(signature)
	binary.Write(&oids, binary.BigEndian, int32(1<<16))
	binary.Write(&oids, binary.BigEndian, int32(0))
	if err := readHeader(&oids); err == nil {
		t.Fatal("stream with OIDs accepted")
	}
}
