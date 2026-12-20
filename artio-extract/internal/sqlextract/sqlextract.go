// Package sqlextract is artio-extract's driver-agnostic SQL reader: given an
// opened *sql.DB and a query, it produces record batches and reports the
// result-set schema for the manifest. Driver specifics (connection strings,
// driver import) live in cmd; this works for any database/sql driver.
//
// It no longer writes anything. Validation, tokenization and the Parquet file
// are the pipeline's stages, so this package holds only the part that is
// genuinely specific to reading a SQL result set.
//
// Raw-extract philosophy: no transformations. Types map conservatively —
// integers and floats to their Arrow equivalents (an unsigned integer to the
// next signed width that holds it, UNSIGNED BIGINT to DECIMAL(20,0)), each
// value range-checked against its declared type; DECIMAL, DATE, TIME and
// TIMESTAMP to strings (exact textual fidelity, no precision or timezone
// reinterpretation); BLOB to binary. Anything unrecognized: string.
package sqlextract

import (
	"context"
	"database/sql"
	"fmt"
	"math"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// colKind routes scanning and appending per column.
type colKind int

const (
	kindInt8 colKind = iota
	kindInt16
	kindInt32
	kindInt64
	kindUint64 // DECIMAL(20,0): the only Parquet type every CDP reader takes that holds 2^64-1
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
	// lo and hi bound an integer column's values: the declared type's range,
	// which for an unsigned type is narrower than the width it is written in.
	lo, hi int64
}

// The Parquet types an integer column is written as. Hive and Impala read a
// column only from the physical type and annotation its table type expects,
// and neither (nor Iceberg) has unsigned types. So a signed type keeps its own width
// (TINYINT is INT32 annotated INT(8)) and an unsigned one is written in the
// next signed width that holds every value it allows: UNSIGNED TINYINT and
// SMALLINT as INT32, UNSIGNED INT as INT64, UNSIGNED BIGINT as DECIMAL(20,0).
const decimalUint64Precision = 20

// tinyintSigned reports whether the engine's TINYINT is -128..127. It is in
// MySQL (and SQLite, which takes MySQL's spelling); SQL Server's and Sybase
// ASE's are 0..255, the same name for an unsigned byte.
func tinyintSigned(db *sql.DB) bool { return !isSQLServer(db) && !isSybase(db) }

// Extract runs query against db, pushes the rows through the given stages and
// writes the result to outPath as Parquet. Returns row count and the manifest
// field list.
//
// The stages are the caller's: it knows what the contract asked for. This
// package only knows how to read a result set.
func Extract(db *sql.DB, query, outPath string, batchSize int,
	stages []pipeline.Transform, opts ...Option) (int, []manifest.Field, []pipeline.Shard, error) {
	return ExtractSharded(db, query, outPath, batchSize, 0, stages, opts...)
}

// ExtractSharded runs query and writes the result as bounded shards.
func ExtractSharded(db *sql.DB, query, outPath string, batchSize int,
	shardBytes int64, stages []pipeline.Transform, opts ...Option) (int, []manifest.Field, []pipeline.Shard, error) {
	rows, err := db.Query(query)
	if err != nil {
		return 0, nil, nil, fmt.Errorf("query: %w", err)
	}
	defer rows.Close()
	return RunToSharded(rows, outPath, batchSize, shardBytes, stages, append(opts[:len(opts):len(opts)], withSource(db))...)
}

// RunTo streams an opened result set through the stages into one Parquet file.
//
// Shared by the serial path and every parallel worker: each worker owns its
// rows and its output file, and the stages are shared and safe for concurrent
// use.
func RunTo(rows *sql.Rows, outPath string, batchSize int,
	stages []pipeline.Transform, opts ...Option) (int, []manifest.Field, []pipeline.Shard, error) {
	return RunToSharded(rows, outPath, batchSize, 0, stages, opts...)
}

// RunToSharded streams the result set to outPath as one or more bounded
// shards, and reports what it wrote.
//
// outPath may be a local path or an object URL. When it is remote the shards
// leave as they complete, so nothing accumulates on the source machine —
// neither a full copy of the table nor, for a protected column, anything
// recoverable from local disk.
func RunToSharded(rows *sql.Rows, outPath string, batchSize int, shardBytes int64,
	stages []pipeline.Transform, opts ...Option) (int, []manifest.Field, []pipeline.Shard, error) {
	o := applyOptions(opts)
	base, err := newReader(rows, batchSize, o.signedTinyint)
	if err != nil {
		return 0, nil, nil, err
	}
	defer base.Close()
	// The added columns — the business day above all — ride on the reader,
	// so the writer's schema and the manifest carry them from the first row.
	var r pipeline.Reader = base
	if len(o.added) > 0 {
		if r, err = withAdded(base, o.added); err != nil {
			return 0, nil, nil, err
		}
	}

	// The primary and every mirror in one pass, as the unload path does.
	sink, _, err := pipeline.NewMirrorSink(append([]string{outPath}, o.mirrors...))
	if err != nil {
		return 0, r.Fields(), nil, err
	}
	w := pipeline.NewShardedWriter(sink, r.Schema(), shardBytes)
	n, err := pipeline.Run(r, stages, w)
	return int(n), r.Fields(), w.Shards(), err
}

func arrowType(k colKind) arrow.DataType {
	switch k {
	case kindInt8:
		return arrow.PrimitiveTypes.Int8
	case kindUint64:
		return &arrow.Decimal128Type{Precision: decimalUint64Precision, Scale: 0}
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
// default-to-string fallback keeps unknown types lossless. signedTinyint is
// tinyintSigned for the connection the column comes from.
func classify(ct *sql.ColumnType, signedTinyint bool) column {
	name := ct.Name()
	t := strings.ToUpper(ct.DatabaseTypeName())
	nullable := true
	if n, ok := ct.Nullable(); ok {
		nullable = n
	}
	c := column{name: name, null: nullable, kind: kindString, desc: strings.ToLower(t)}
	if k, lo, hi, ok := integerType(t, signedTinyint); ok {
		c.kind, c.lo, c.hi = k, lo, hi
		return c
	}
	// Drivers report their own spelling, not the SQL standard's. pgx says INT8
	// where the standard says BIGINT, and matching only the standard names
	// meant every Postgres integer column was written to Parquet as text —
	// silently, since the descriptor and therefore the fingerprint are taken
	// from the driver name either way. A warehouse full of stringly-typed keys
	// is slower to scan and cannot answer a range predicate.
	switch {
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

// integerType maps an integer type name, signed or unsigned, to the kind it is
// written as and the range its values must lie in. UNSIGNED comes before the
// name from MySQL's and Sybase's drivers (UNSIGNED INT) and after it in DDL,
// which is what SQLite reports (INT UNSIGNED); SQLite also documents
// UNSIGNED BIG INT.
func integerType(t string, signedTinyint bool) (k colKind, lo, hi int64, ok bool) {
	words := strings.Fields(t)
	unsigned := false
	base := words[:0:0]
	for _, w := range words {
		if w == "UNSIGNED" {
			unsigned = true
			continue
		}
		base = append(base, w)
	}
	switch strings.Join(base, " ") {
	case "TINYINT", "INT1":
		if unsigned || !signedTinyint {
			return kindInt32, 0, math.MaxUint8, true
		}
		return kindInt8, math.MinInt8, math.MaxInt8, true
	case "SMALLINT", "INT2":
		if unsigned {
			return kindInt32, 0, math.MaxUint16, true
		}
		return kindInt16, math.MinInt16, math.MaxInt16, true
	case "MEDIUMINT":
		if unsigned {
			return kindInt32, 0, 1<<24 - 1, true
		}
		return kindInt32, -1 << 23, 1<<23 - 1, true
	case "INTEGER", "INT", "INT4":
		if unsigned {
			return kindInt64, 0, math.MaxUint32, true
		}
		return kindInt32, math.MinInt32, math.MaxInt32, true
	case "BIGINT", "INT8", "BIG INT":
		if unsigned {
			return kindUint64, 0, 0, true // range-checked as text, in appendRow
		}
		return kindInt64, math.MinInt64, math.MaxInt64, true
	}
	return 0, 0, 0, false
}

// Schema reports the columns a query will produce, without reading any rows.
//
// It lives here, beside classify, because the schema the authoring UI writes
// into a contract has to be the schema this extractor will report at run time.
// A 180-pipeline run found what happens otherwise: artio-ingest-api read a Postgres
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
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped in a WHERE 1=0 metadata probe
	probe := fmt.Sprintf("SELECT * FROM (%s) artio_schema WHERE 1=0", query) // #nosec G201 -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped in a WHERE 1=0 metadata probe
	if isSQLite(db) {
		// SQLite has no column types, only value affinities, and the driver
		// reports what it sees: an empty result set yields the declared type
		// while a populated one yields the type of the values. Probing with
		// WHERE 1=0 therefore described a schema the extract would not
		// produce, and every SQLite contract failed on its first run with the
		// table expecting int and the file holding string.
		//
		// One row is enough and is still bounded.
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped in a LIMIT 1 probe for SQLite
		probe = fmt.Sprintf("SELECT * FROM (%s) artio_schema LIMIT 1", query)
	}
	// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- probe is the author's -query/-from-table SQL wrapped above in constant text only (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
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
	signed := tinyintSigned(db)
	for _, ct := range cts {
		c := classify(ct, signed)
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
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped for the -sample authoring read
	bounded := fmt.Sprintf("SELECT * FROM (%s) artio_sample", query) // #nosec G201 -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped for the -sample authoring read

	// Not every engine spells a row limit the same way, and getting it wrong is
	// a full table scan rather than an error.
	switch {
	case isOracle(db):
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- adds only the integer -sample limit (%d) to the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		bounded = fmt.Sprintf("%s WHERE ROWNUM <= %d", bounded, limit)
	case isSQLServer(db), isSybase(db):
		// Adaptive Server spells it as SQL Server does; LIMIT is a syntax error there.
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- adds only the integer -sample limit (%d) to the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		bounded = fmt.Sprintf("SELECT TOP %d * FROM (%s) artio_sample", limit, query)
	case isDB2(db):
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- adds only the integer -sample limit (%d) to the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		bounded = fmt.Sprintf("%s FETCH FIRST %d ROWS ONLY", bounded, limit)
	default:
		// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- adds only the integer -sample limit (%d) to the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		bounded = fmt.Sprintf("%s LIMIT %d", bounded, limit)
	}

	// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- bounded is the author's -query/-from-table SQL plus an integer row limit (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	result, err := db.QueryContext(ctx, bounded)
	if err != nil {
		return nil, nil, fmt.Errorf("sample: %w", err)
	}
	defer result.Close()

	cols, err = result.Columns()
	if err != nil {
		return nil, nil, err
	}
	// Each value as the extract reads it (reader.go's text): a driver's own
	// decimal type, which a RawBytes refuses, at its column's scale.
	scales := make([]int, len(cols))
	for i := range scales {
		scales[i] = -1
	}
	if cts, err := result.ColumnTypes(); err == nil && len(cts) == len(cols) {
		for i, ct := range cts {
			if _, s, ok := ct.DecimalSize(); ok {
				scales[i] = int(s)
			}
		}
	}
	for result.Next() {
		holders := make([]any, len(cols))
		for i := range holders {
			holders[i] = &text{scale: scales[i]}
		}
		if err := result.Scan(holders...); err != nil {
			return nil, nil, fmt.Errorf("scan sample: %w", err)
		}
		row := make(map[string]string, len(cols))
		for i, name := range cols {
			row[name] = holders[i].(*text).String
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

// IBM's driver is *go_ibm_db.Driver: matching "DB2" never matched it, and
// every Db2 connection was taken for Postgres (listing asked for
// INFORMATION_SCHEMA, which Db2 does not have).
func isDB2(db *sql.DB) bool {
	n := driverName(db)
	return strings.Contains(n, "go_ibm_db") || strings.Contains(n, "DB2")
}
func isSQLite(db *sql.DB) bool { return strings.Contains(driverName(db), "sqlite") }
func isMySQL(db *sql.DB) bool  { return strings.Contains(driverName(db), "mysql") }
func isSybase(db *sql.DB) bool { return strings.Contains(driverName(db), "tds") }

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
