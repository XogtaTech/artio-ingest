package sqlextract

import (
	"database/sql"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// AddedColumn is a constant column the source does not carry: the business
// day a control file named, which system the rows came from. The value is
// already resolved by the time it reaches here; every row of the run gets
// the same one, which is what makes it a partition a snapshot can own.
type AddedColumn struct {
	Name  string
	Type  string // string | long | date | timestamp
	Value string
}

// Option adjusts an extraction.
type Option func(*options)

type options struct {
	added   []AddedColumn
	mirrors []string
	dialect string
	// signedTinyint is tinyintSigned for the source connection; set by the
	// entry points that hold the *sql.DB, true when nothing says otherwise.
	signedTinyint bool
}

// withSource records what the reader needs to know about the connection the
// rows come from: whether its TINYINT is signed.
func withSource(db *sql.DB) Option {
	return func(o *options) { o.signedTinyint = tinyintSigned(db) }
}

// WithDialect names the driver, so an identifier that the dialect would fold
// away is quoted where it is placed into a query. Empty leaves every
// identifier bare, which is what every caller did before this existed.
func WithDialect(driver string) Option {
	return func(o *options) { o.dialect = driver }
}

// WithMirrors writes every shard to these further locations in the same
// pass as the primary: one read of the source, byte-identical copies.
func WithMirrors(outs []string) Option {
	return func(o *options) { o.mirrors = append(o.mirrors, outs...) }
}

// WithAdded appends constant columns to every record written and to the
// manifest's schema.
func WithAdded(cols []AddedColumn) Option {
	return func(o *options) { o.added = append(o.added, cols...) }
}

func applyOptions(opts []Option) options {
	o := options{signedTinyint: true}
	for _, apply := range opts {
		apply(&o)
	}
	return o
}

// WrapAdded wraps any reader so its schema and every record carry the added
// columns: a stream's window gets the business day its control file named
// exactly as a table's snapshot does. No added columns, no wrapping.
func WrapAdded(r pipeline.Reader, cols []AddedColumn) (pipeline.Reader, error) {
	return withAdded(r, cols)
}

// withAdded wraps a reader so its schema and every record carry the added
// columns. No added columns, no wrapping.
func withAdded(r pipeline.Reader, cols []AddedColumn) (pipeline.Reader, error) {
	if len(cols) == 0 {
		return r, nil
	}
	base := r.Schema()
	fields := append([]arrow.Field{}, base.Fields()...)
	// The manifest's fields, and so the fingerprint drift is judged by, stay
	// the SOURCE columns — as the file path keeps them — so that adding a
	// column to a running contract does not read as the source changing.
	// The written file carries the added columns; the table is created
	// from the file.
	mfields := append([]manifest.Field{}, r.Fields()...)
	values := make([]func(int) (arrow.Array, error), len(cols))
	for i, c := range cols {
		name := strings.TrimSpace(c.Name)
		if name == "" {
			return nil, fmt.Errorf("added column %d has no name", i+1)
		}
		if _, ok := base.FieldsByName(name); ok {
			return nil, fmt.Errorf("added column %q is already a source column", name)
		}
		var dt arrow.DataType
		var desc string
		var build func(int) (arrow.Array, error)
		switch strings.ToLower(c.Type) {
		case "string":
			dt, desc = arrow.BinaryTypes.String, "string"
			v := c.Value
			build = func(n int) (arrow.Array, error) {
				b := array.NewStringBuilder(memory.DefaultAllocator)
				defer b.Release()
				for j := 0; j < n; j++ {
					b.Append(v)
				}
				return b.NewArray(), nil
			}
		case "long":
			dt, desc = arrow.PrimitiveTypes.Int64, "int64"
			v, err := strconv.ParseInt(strings.TrimSpace(c.Value), 10, 64)
			if err != nil {
				return nil, fmt.Errorf("added column %s: %q is not a long", name, c.Value)
			}
			build = func(n int) (arrow.Array, error) {
				b := array.NewInt64Builder(memory.DefaultAllocator)
				defer b.Release()
				for j := 0; j < n; j++ {
					b.Append(v)
				}
				return b.NewArray(), nil
			}
		case "date":
			dt, desc = arrow.FixedWidthTypes.Date32, "date"
			t, err := time.Parse("2006-01-02", strings.TrimSpace(c.Value))
			if err != nil {
				return nil, fmt.Errorf("added column %s: %q is not YYYY-MM-DD", name, c.Value)
			}
			v := arrow.Date32FromTime(t)
			build = func(n int) (arrow.Array, error) {
				b := array.NewDate32Builder(memory.DefaultAllocator)
				defer b.Release()
				for j := 0; j < n; j++ {
					b.Append(v)
				}
				return b.NewArray(), nil
			}
		case "timestamp":
			ts := &arrow.TimestampType{Unit: arrow.Microsecond, TimeZone: "UTC"}
			dt, desc = ts, "timestamp"
			t, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(c.Value))
			if err != nil {
				return nil, fmt.Errorf("added column %s: %q is not an RFC3339 timestamp", name, c.Value)
			}
			v := arrow.Timestamp(t.UnixMicro())
			build = func(n int) (arrow.Array, error) {
				b := array.NewTimestampBuilder(memory.DefaultAllocator, ts)
				defer b.Release()
				for j := 0; j < n; j++ {
					b.Append(v)
				}
				return b.NewArray(), nil
			}
		default:
			return nil, fmt.Errorf("added column %s: type %q is not string, long, date or timestamp", name, c.Type)
		}
		_ = desc
		fields = append(fields, arrow.Field{Name: name, Type: dt, Nullable: false})
		values[i] = build
	}
	return &addedReader{inner: r, schema: arrow.NewSchema(fields, nil), fields: mfields, values: values}, nil
}

type addedReader struct {
	inner  pipeline.Reader
	schema *arrow.Schema
	fields []manifest.Field
	values []func(int) (arrow.Array, error)
}

func (a *addedReader) Schema() *arrow.Schema    { return a.schema }
func (a *addedReader) Fields() []manifest.Field { return a.fields }
func (a *addedReader) Close() error             { return a.inner.Close() }

func (a *addedReader) Next() (arrow.Record, error) {
	rec, err := a.inner.Next()
	if err != nil {
		return nil, err
	}
	defer rec.Release()
	n := int(rec.NumRows())
	cols := make([]arrow.Array, 0, len(a.schema.Fields()))
	cols = append(cols, rec.Columns()...)
	for _, build := range a.values {
		arr, err := build(n)
		if err != nil {
			return nil, err
		}
		defer arr.Release()
		cols = append(cols, arr)
	}
	return array.NewRecord(a.schema, cols, int64(n)), nil
}
