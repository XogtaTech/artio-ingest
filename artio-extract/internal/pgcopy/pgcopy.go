// Package pgcopy reads PostgreSQL binary COPY streams — the -bulk fast path
// for Postgres. The binary format is documented in the PostgreSQL manual
// (COPY, "Binary Format").
//
// It decodes the wire format and nothing else. The values it produces are the
// ones pgx's database/sql driver produces for the same query, and they are
// handed to sqlextract's reader, so a -bulk extract maps types and formats
// values exactly as the ordinary read does and writes the same Parquet.
//
// That is a change. This package used to carry its own type mapping and its own
// value formatting, and the two paths disagreed: a boolean column was a Parquet
// boolean here and a string there (while the manifest, described by the
// ordinary path, said string), timestamps were formatted differently, and any
// type the mapping did not name — interval, every array — was refused, and
// the refusal hung the process instead of reporting itself (see cmd's
// bulkRead).
//
// How the values are kept identical: database/sql's pgx driver asks for a
// fixed set of intrinsic types in binary and everything else in text. A COPY
// stream has one format for the whole stream, so CopySQL keeps the intrinsic
// columns as they are and has the server render every other column through
// its type's own output function — the same function that produces the text
// format the driver would have received. Every Postgres type has one, so no
// result column is refused for its type.
package pgcopy

import (
	"database/sql"
	"database/sql/driver"
	"fmt"
	"io"
	"strconv"
	"strings"

	"github.com/jackc/pgx/v5/pgtype"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// Column is one result column as the server describes it.
type Column struct {
	Name string
	OID  uint32
	// Output is the type's output function (pg_type.typoutput, as regproc
	// text), used when the column is not Native. OutputFunctions looks it up.
	Output string
}

// nativeOIDs are the types pgx's database/sql driver reads in binary
// (stdlib's databaseSQLResultFormats). Everything else it reads as text.
var nativeOIDs = map[uint32]bool{
	pgtype.BoolOID:        true,
	pgtype.ByteaOID:       true,
	pgtype.CIDOID:         true,
	pgtype.DateOID:        true,
	pgtype.Float4OID:      true,
	pgtype.Float8OID:      true,
	pgtype.Int2OID:        true,
	pgtype.Int4OID:        true,
	pgtype.Int8OID:        true,
	pgtype.OIDOID:         true,
	pgtype.TimestampOID:   true,
	pgtype.TimestamptzOID: true,
	pgtype.XIDOID:         true,
}

// Native reports whether a column of this type travels in the COPY stream in
// its own binary form. The others travel as text.
func Native(oid uint32) bool { return nativeOIDs[oid] }

// OutputFunctionsSQL returns, for the type OIDs in $1 (an oid[]), each type's
// output function as text usable in a query (schema-qualified and quoted
// where the search path needs it).
const OutputFunctionsSQL = "SELECT oid, typoutput::regproc::text FROM pg_catalog.pg_type WHERE oid = ANY($1)"

// CopySQL wraps query in the binary COPY that streams it.
//
// The result's columns are renamed positionally (a column alias list on the
// derived table), so a query whose result has two columns of the same name —
// a join that selects both ids — is still addressable column by column.
// Native columns pass through; every other column is rendered by its output
// function, textin(<output>(col)), which is NULL for NULL. A plain ::text cast
// would not do: for some types (character, inet) the cast is a function of its
// own and is not the text the driver would have read.
func CopySQL(query string, cols []Column) (string, error) {
	if len(cols) == 0 {
		return "", fmt.Errorf("copy: the query returns no columns")
	}
	aliases := make([]string, len(cols))
	exprs := make([]string, len(cols))
	for i, c := range cols {
		a := "c" + strconv.Itoa(i+1)
		aliases[i] = a
		ref := "artio_extract_b." + a
		if Native(c.OID) {
			exprs[i] = ref
			continue
		}
		if c.Output == "" || c.Output == "-" {
			return "", fmt.Errorf("column %s: type OID %d has no output function; "+
				"-bulk cannot carry it (cast it in the query, or read without -bulk)", c.Name, c.OID)
		}
		exprs[i] = "pg_catalog.textin(" + c.Output + "(" + ref + "))"
	}
	return "COPY (SELECT " + strings.Join(exprs, ", ") +
		" FROM (" + query + ") artio_extract_b(" + strings.Join(aliases, ", ") +
		")) TO STDOUT (FORMAT binary)", nil
}

// valueFunc turns one non-NULL field of the COPY stream into the value the
// database/sql driver would have returned for it.
type valueFunc func(src []byte) (driver.Value, error)

// valueFuncs mirrors pgx stdlib's Rows.initValueFuncs for the native types,
// read in binary exactly as the driver reads them. A non-native column arrives
// as its type's text output (CopySQL), which is what the driver's text read
// returns as a string.
func valueFuncs(m *pgtype.Map, cols []Column) []valueFunc {
	const binary = pgtype.BinaryFormatCode
	fns := make([]valueFunc, len(cols))
	for i, c := range cols {
		oid := c.OID
		switch oid {
		case pgtype.BoolOID:
			var d bool
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return d, err
			}
		case pgtype.ByteaOID:
			var d []byte
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return d, err
			}
		case pgtype.CIDOID, pgtype.OIDOID, pgtype.XIDOID:
			var d pgtype.Uint32
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				if err := plan.Scan(src, &d); err != nil {
					return nil, err
				}
				return d.Value()
			}
		case pgtype.DateOID:
			var d pgtype.Date
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				if err := plan.Scan(src, &d); err != nil {
					return nil, err
				}
				return d.Value()
			}
		case pgtype.Float4OID:
			var d float32
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return float64(d), err
			}
		case pgtype.Float8OID:
			var d float64
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return d, err
			}
		case pgtype.Int2OID:
			var d int16
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return int64(d), err
			}
		case pgtype.Int4OID:
			var d int32
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return int64(d), err
			}
		case pgtype.Int8OID:
			var d int64
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				err := plan.Scan(src, &d)
				return d, err
			}
		case pgtype.TimestampOID:
			var d pgtype.Timestamp
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				if err := plan.Scan(src, &d); err != nil {
					return nil, err
				}
				return d.Value()
			}
		case pgtype.TimestamptzOID:
			var d pgtype.Timestamptz
			plan := m.PlanScan(oid, binary, &d)
			fns[i] = func(src []byte) (driver.Value, error) {
				if err := plan.Scan(src, &d); err != nil {
					return nil, err
				}
				// In UTC, as the ordinary read's connection reads it (openDriver).
				d.Time = d.Time.UTC()
				return d.Value()
			}
		default:
			// The type's text output, as the server rendered it.
			fns[i] = func(src []byte) (driver.Value, error) {
				return string(src), nil
			}
		}
	}
	return fns
}

// Decode reads a COPY stream of cols, typed by cts (the database/sql column
// types of the same query), through the stages into Parquet at outPath, and
// reports the rows written.
//
// The reader is sqlextract's — the one the ordinary read uses — fed by Rows,
// so both paths map types and format values identically. On any error Decode
// returns without draining r: the caller owns the writer at the other end and
// must unblock it (cmd's bulkRead closes the pipe with the error).
func Decode(r io.Reader, cols []Column, cts []*sql.ColumnType, outPath string, batchSize int,
	stages []pipeline.Transform) (int, error) {
	rdr, err := sqlextract.NewSourceReader(NewRows(r, cols), cts, batchSize)
	if err != nil {
		return 0, err
	}
	defer rdr.Close()
	w, err := pipeline.NewParquetWriter(outPath, rdr.Schema())
	if err != nil {
		return 0, err
	}
	n, err := pipeline.Run(rdr, stages, w)
	return int(n), err
}
