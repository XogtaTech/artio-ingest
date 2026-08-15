// Package sqlextract is snook-extract's driver-agnostic SQL-to-Parquet engine:
// given an opened *sql.DB and a query, it streams rows into Parquet in
// bounded-memory batches and reports the result-set schema for the
// manifest. Driver specifics (connection strings, driver import) live in
// cmd; this engine works for any database/sql driver, which is how the
// non-DB2 engines will slot in later.
//
// Raw-extract philosophy: no transformations. Types map conservatively —
// integers and floats to their Arrow equivalents; DECIMAL, DATE, TIME and
// TIMESTAMP to strings (exact textual fidelity, no precision or timezone
// reinterpretation); BLOB to binary. Anything unrecognized: string.
package sqlextract

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/XogtaTech/snook-extract/internal/manifest"
)

// colKind routes scanning and appending per column.
type colKind int

const (
	kindInt16 colKind = iota
	kindInt32
	kindInt64
	kindFloat32
	kindFloat64
	kindString
	kindBinary
)

type column struct {
	name string
	kind colKind
	desc string // manifest type descriptor, e.g. "decimal(9,2)"
	null bool
}

// Extract runs query against db and writes the result to outPath as
// Parquet (Snappy). Returns row count and the manifest field list.
func Extract(db *sql.DB, query, outPath string, batchSize int, tok Tokenizer) (int, []manifest.Field, error) {
	rows, err := db.Query(query)
	if err != nil {
		return 0, nil, fmt.Errorf("query: %w", err)
	}
	defer rows.Close()
	return writeRows(rows, outPath, batchSize, tok)
}

// Tokenizer protects values on their way past, before anything is written.
//
// It is an interface rather than the tokstage type so this package keeps its
// dependencies, and so the write path can be tested against a stub that fails
// on demand. nil means the contract declared nothing to protect.
type Tokenizer interface {
	// Names are the columns the contract says are protected.
	Names() []string
	// Protects reports whether this column's values are transformed.
	Protects(column string) bool
	// Apply returns the protected form of one value.
	Apply(column, value string) (string, error)
}

// writeRows streams an opened result set to a Parquet file. Shared by the
// serial path and every parallel worker (each worker owns its rows, its
// builder and its part file; only the Tokenizer is shared, and it is safe for
// concurrent use).
func writeRows(rows *sql.Rows, outPath string, batchSize int, tok Tokenizer) (int, []manifest.Field, error) {
	if batchSize <= 0 {
		batchSize = 10000
	}
	cts, err := rows.ColumnTypes()
	if err != nil {
		return 0, nil, fmt.Errorf("column types: %w", err)
	}
	cols := make([]column, len(cts))
	afields := make([]arrow.Field, len(cts))
	mfields := make([]manifest.Field, len(cts))
	for i, ct := range cts {
		cols[i] = classify(ct)
		afields[i] = arrow.Field{Name: cols[i].name, Type: arrowType(cols[i].kind), Nullable: true}
		mfields[i] = manifest.Field{Name: cols[i].name, Type: cols[i].desc, Nullable: cols[i].null}
	}
	schema := arrow.NewSchema(afields, nil)

	out, err := os.Create(outPath)
	if err != nil {
		return 0, nil, err
	}
	defer out.Close()
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, out, props, pqarrow.DefaultWriterProps())
	if err != nil {
		return 0, nil, fmt.Errorf("parquet writer: %w", err)
	}
	rb := array.NewRecordBuilder(memory.NewGoAllocator(), schema)
	defer rb.Release()

	// One scan target per column, chosen by kind. Null-aware types so SQL
	// NULL survives to Parquet null.
	targets := make([]any, len(cols))
	for i, c := range cols {
		switch c.kind {
		case kindInt16, kindInt32, kindInt64:
			targets[i] = new(sql.NullInt64)
		case kindFloat32, kindFloat64:
			targets[i] = new(sql.NullFloat64)
		default: // strings, decimals, temporals, binary — textual/byte fidelity
			targets[i] = new(sql.NullString)
		}
	}

	// Every column the contract says is protected has to be here, and has to be
	// text. A protected column that is absent, or that arrives as an integer
	// and so never passes the string branch below, would be written exactly as
	// it was read while the contract and the catalog both say it was
	// protected — which is the failure this whole stage exists to prevent.
	if tok != nil {
		present := make(map[string]colKind, len(cols))
		for _, c := range cols {
			present[strings.ToUpper(c.name)] = c.kind
		}
		for _, name := range tok.Names() {
			kind, ok := present[strings.ToUpper(name)]
			if !ok {
				_ = fw.Close()
				return 0, mfields, fmt.Errorf(
					"tokenization names column %q, which this query does not return; "+
						"refusing to write a file the contract claims is protected", name)
			}
			if kind != kindString {
				_ = fw.Close()
				return 0, mfields, fmt.Errorf(
					"column %q is declared protected but does not arrive as text, and "+
						"only text columns can be format-preserved; cast it in the "+
						"query or set its mode to none", name)
			}
		}
	}

	total, pending := 0, 0
	flush := func() error {
		if pending == 0 {
			return nil
		}
		rec := rb.NewRecord()
		defer rec.Release()
		pending = 0
		return fw.Write(rec)
	}

	for rows.Next() {
		if err := rows.Scan(targets...); err != nil {
			_ = fw.Close()
			return total, mfields, fmt.Errorf("scan row %d: %w", total+1, err)
		}
		for i, c := range cols {
			b := rb.Field(i)
			switch c.kind {
			case kindInt16:
				v := targets[i].(*sql.NullInt64)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.Int16Builder).Append(int16(v.Int64))
				}
			case kindInt32:
				v := targets[i].(*sql.NullInt64)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.Int32Builder).Append(int32(v.Int64))
				}
			case kindInt64:
				v := targets[i].(*sql.NullInt64)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.Int64Builder).Append(v.Int64)
				}
			case kindFloat32:
				v := targets[i].(*sql.NullFloat64)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.Float32Builder).Append(float32(v.Float64))
				}
			case kindFloat64:
				v := targets[i].(*sql.NullFloat64)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.Float64Builder).Append(v.Float64)
				}
			case kindBinary:
				v := targets[i].(*sql.NullString)
				if !v.Valid {
					b.AppendNull()
				} else {
					b.(*array.BinaryBuilder).Append([]byte(v.String))
				}
			default: // kindString
				v := targets[i].(*sql.NullString)
				if !v.Valid {
					b.AppendNull()
				} else {
					s := v.String
					if tok != nil && tok.Protects(c.name) {
						// Here, and nowhere later. The value is protected
						// between the driver and the builder, so the cleartext
						// only ever exists in this row's scan target.
						out, err := tok.Apply(c.name, s)
						if err != nil {
							_ = fw.Close()
							return total, mfields, fmt.Errorf(
								"row %d: %w", total+1, err)
						}
						s = out
					}
					b.(*array.StringBuilder).Append(s)
				}
			}
		}
		total++
		pending++
		if pending >= batchSize {
			if err := flush(); err != nil {
				_ = fw.Close()
				return total, mfields, fmt.Errorf("write batch: %w", err)
			}
		}
	}
	if err := rows.Err(); err != nil {
		_ = fw.Close()
		return total, mfields, fmt.Errorf("row iteration: %w", err)
	}
	if err := flush(); err != nil {
		_ = fw.Close()
		return total, mfields, fmt.Errorf("write final batch: %w", err)
	}
	if err := fw.Close(); err != nil {
		return total, mfields, fmt.Errorf("close parquet: %w", err)
	}
	return total, mfields, nil
}

func arrowType(k colKind) arrow.DataType {
	switch k {
	case kindInt16:
		return arrow.PrimitiveTypes.Int16
	case kindInt32:
		return arrow.PrimitiveTypes.Int32
	case kindInt64:
		return arrow.PrimitiveTypes.Int64
	case kindFloat32:
		return arrow.PrimitiveTypes.Float32
	case kindFloat64:
		return arrow.PrimitiveTypes.Float64
	case kindBinary:
		return arrow.BinaryTypes.Binary
	default:
		return arrow.BinaryTypes.String
	}
}

// classify maps a driver-reported column type to a scan/append kind and a
// manifest descriptor. DatabaseTypeName strings cover DB2's names; the
// default-to-string fallback keeps unknown types lossless.
func classify(ct *sql.ColumnType) column {
	name := ct.Name()
	t := strings.ToUpper(ct.DatabaseTypeName())
	nullable := true
	if n, ok := ct.Nullable(); ok {
		nullable = n
	}
	c := column{name: name, null: nullable, kind: kindString, desc: strings.ToLower(t)}
	// Drivers report their own spelling, not the SQL standard's. pgx says INT8
	// where the standard says BIGINT, and matching only the standard names
	// meant every Postgres integer column was written to Parquet as text —
	// silently, since the descriptor and therefore the fingerprint are taken
	// from the driver name either way. A warehouse full of stringly-typed keys
	// is slower to scan and cannot answer a range predicate.
	switch {
	case t == "SMALLINT" || t == "INT2":
		c.kind = kindInt16
	case t == "INTEGER" || t == "INT" || t == "INT4" || t == "MEDIUMINT":
		c.kind = kindInt32
	case t == "BIGINT" || t == "INT8":
		c.kind = kindInt64
	case t == "REAL" || t == "FLOAT4":
		c.kind = kindFloat32
	case t == "DOUBLE" || t == "FLOAT" || t == "DOUBLE PRECISION" || t == "FLOAT8":
		c.kind = kindFloat64
	case t == "DECIMAL" || t == "NUMERIC" || t == "DECFLOAT":
		// String for exact textual fidelity — no float rounding, no
		// decimal128 conversion risk. Raw extract preserves; consumers cast.
		c.kind = kindString
		if p, s, ok := ct.DecimalSize(); ok && p > 0 {
			c.desc = fmt.Sprintf("%s(%d,%d)", strings.ToLower(t), p, s)
		}
	case t == "BLOB" || t == "VARBINARY" || t == "BINARY":
		c.kind = kindBinary
	case t == "CHAR" || t == "CHARACTER" || t == "VARCHAR" || t == "CLOB" ||
		t == "GRAPHIC" || t == "VARGRAPHIC" || t == "DBCLOB" || t == "XML":
		c.kind = kindString
		if l, ok := ct.Length(); ok && l > 0 {
			c.desc = fmt.Sprintf("%s(%d)", strings.ToLower(t), l)
		}
	case t == "DATE" || t == "TIME" || t == "TIMESTAMP":
		c.kind = kindString // textual fidelity; no timezone reinterpretation
	}
	return c
}

// Schema reports the columns a query will produce, without reading any rows.
//
// It lives here, beside classify, because the schema the authoring UI writes
// into a contract has to be the schema this extractor will report at run time.
// A 180-pipeline run found what happens otherwise: snook-api read a Postgres
// integer column from the catalog as `integer` while this path reports the
// driver's `int4`, and that single difference changed the contract fingerprint
// for every SQL source with an integer key — which is to say all of them. Every
// such contract failed drift detection on its first execution.
//
// The types come from the driver rather than information_schema deliberately.
// What matters is what the extractor will see, and only the driver can say.
func Schema(ctx context.Context, db *sql.DB, query string) ([]manifest.Field, error) {
	// Wrapped so the query returns no rows: this is a metadata read, and one
	// that scans a table is one nobody runs twice.
	//
	// No AS before the alias. Oracle rejects it — AS introduces a column alias
	// there, not a table one — and every other engine here accepts the bare
	// form, so the portable spelling is the one without it.
	probe := fmt.Sprintf("SELECT * FROM (%s) snook_schema WHERE 1=0", query)
	if isSQLite(db) {
		// SQLite has no column types, only value affinities, and the driver
		// reports what it sees: an empty result set yields the declared type
		// while a populated one yields the type of the values. Probing with
		// WHERE 1=0 therefore described a schema the extract would not
		// produce, and every SQLite contract failed on its first run with the
		// table expecting int and the file holding string.
		//
		// One row is enough and is still bounded.
		probe = fmt.Sprintf("SELECT * FROM (%s) snook_schema LIMIT 1", query)
	}
	rows, err := db.QueryContext(ctx, probe)
	if err != nil {
		return nil, fmt.Errorf("read schema: %w", err)
	}
	defer rows.Close()

	cts, err := rows.ColumnTypes()
	if err != nil {
		return nil, fmt.Errorf("column types: %w", err)
	}

	fields := make([]manifest.Field, 0, len(cts))
	for _, ct := range cts {
		c := classify(ct)
		dt := arrowType(c.kind)
		fields = append(fields, manifest.Field{
			Name:         c.name,
			Type:         c.desc,
			Nullable:     c.null,
			PhysicalType: manifest.PhysicalType(dt),
			IcebergType:  manifest.IcebergType(dt),
		})
	}
	return fields, nil
}

// Sample reads a bounded number of rows for the authoring UI, as strings.
//
// It lives beside Schema for the same reason Schema lives beside classify: the
// rows a person classifies should come from the reader that will do the
// extract. Two readers is how a column samples as one thing and extracts as
// another, and this platform has already paid for that twice.
//
// Values come back as strings because the caller is a classifier looking at
// text, not a query engine. NULL becomes the empty string, which is what the
// UI shows anyway.
//
// The limit is applied in the database. Pulling a table across the wire to slice
// it in the client is the opposite of a bounded read, and this is the data the
// bound exists for.
func Sample(ctx context.Context, db *sql.DB, query string, limit int) (cols []string, rows []map[string]string, err error) {
	if limit <= 0 {
		limit = 200
	}
	bounded := fmt.Sprintf("SELECT * FROM (%s) snook_sample", query)

	// Not every engine spells a row limit the same way, and getting it wrong is
	// a full table scan rather than an error.
	switch {
	case isOracle(db):
		bounded = fmt.Sprintf("%s WHERE ROWNUM <= %d", bounded, limit)
	case isSQLServer(db):
		bounded = fmt.Sprintf("SELECT TOP %d * FROM (%s) snook_sample", limit, query)
	case isDB2(db):
		bounded = fmt.Sprintf("%s FETCH FIRST %d ROWS ONLY", bounded, limit)
	default:
		bounded = fmt.Sprintf("%s LIMIT %d", bounded, limit)
	}

	result, err := db.QueryContext(ctx, bounded)
	if err != nil {
		return nil, nil, fmt.Errorf("sample: %w", err)
	}
	defer result.Close()

	cols, err = result.Columns()
	if err != nil {
		return nil, nil, err
	}
	for result.Next() {
		holders := make([]any, len(cols))
		for i := range holders {
			holders[i] = new(sql.RawBytes)
		}
		if err := result.Scan(holders...); err != nil {
			return nil, nil, fmt.Errorf("scan sample: %w", err)
		}
		row := make(map[string]string, len(cols))
		for i, name := range cols {
			if rb := holders[i].(*sql.RawBytes); rb != nil {
				row[name] = string(*rb)
			}
		}
		rows = append(rows, row)
	}
	return cols, rows, result.Err()
}

// The driver in use decides how a row limit is spelled. Detected from the
// driver's own type name rather than passed in, so a caller cannot get it
// wrong independently of the connection it opened.
func driverName(db *sql.DB) string {
	return fmt.Sprintf("%T", db.Driver())
}

func isOracle(db *sql.DB) bool    { return strings.Contains(driverName(db), "go_ora") }
func isSQLServer(db *sql.DB) bool { return strings.Contains(driverName(db), "mssql") }
func isDB2(db *sql.DB) bool       { return strings.Contains(driverName(db), "DB2") }
func isSQLite(db *sql.DB) bool    { return strings.Contains(driverName(db), "sqlite") }
func isMySQL(db *sql.DB) bool     { return strings.Contains(driverName(db), "mysql") }
func isSybase(db *sql.DB) bool    { return strings.Contains(driverName(db), "tds") }

// dialectOf names the engine behind a connection, for the places SQL is not
// portable — row limits, pagination and catalog listing. The first two fail as
// a full scan rather than as an error when guessed wrongly; the third returns
// somebody else's system tables.
//
// MySQL was missing here and fell through to the postgres branch. Pagination
// survived that by coincidence, because both spell it LIMIT/OFFSET — listing
// did not, and returned 255 relations including mysql.columns_priv.
func dialectOf(db *sql.DB) string {
	switch {
	case isOracle(db):
		return "oracle"
	case isSQLServer(db):
		return "sqlserver"
	case isDB2(db):
		return "db2"
	case isSQLite(db):
		return "sqlite"
	case isMySQL(db):
		return "mysql"
	case isSybase(db):
		return "sybase"
	}
	return "postgres"
}
