package ice

import (
	"context"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/catalog"
	"github.com/apache/iceberg-go/table"
)

// Reading a catalog without loading a table from it.
//
// Authoring needs to answer "what is already there" before a pipeline names a
// destination. Doing that here rather than in the authoring API is the same
// rule the source side follows: the component that talks to a catalog in anger
// is the one that should answer questions about it, because two implementations
// of the same question eventually give two answers.

// OpenCatalog loads a catalog without requiring a table to exist in it.
//
// Open takes an identifier and fails when the table is missing, which is right
// for a load and wrong for browsing — the whole point of browsing is to look
// before there is anything to load.
func OpenCatalog(ctx context.Context, catalogType, uri string, props map[string]string) (catalog.Catalog, error) {
	p := iceberg.Properties{"type": catalogType, "uri": uri}
	for k, v := range props {
		p[k] = v
	}
	cat, err := catalog.Load(ctx, "snook-load", p)
	if err != nil {
		return nil, fmt.Errorf("load catalog (%s %s): %w", catalogType, uri, err)
	}
	return cat, nil
}

// Namespaces lists the catalog's top-level namespaces.
func Namespaces(ctx context.Context, cat catalog.Catalog) ([]string, error) {
	idents, err := cat.ListNamespaces(ctx, nil)
	if err != nil {
		return nil, fmt.Errorf("list namespaces: %w", err)
	}
	out := make([]string, 0, len(idents))
	for _, id := range idents {
		out = append(out, strings.Join(id, "."))
	}
	sort.Strings(out)
	return out, nil
}

// Tables lists the tables in one namespace.
//
// v0.6.0 returns an iterator whose error is delivered per item rather than
// once at the end, so a partial listing is possible: what could be read is
// returned along with the failure, because half a list plus a reason is more
// use to someone choosing a table than neither.
func Tables(ctx context.Context, cat catalog.Catalog, namespace string) ([]string, error) {
	var out []string
	var failure error
	for ident, err := range cat.ListTables(ctx, strings.Split(namespace, ".")) {
		if err != nil {
			failure = fmt.Errorf("list tables in %s: %w", namespace, err)
			break
		}
		out = append(out, strings.Join(ident, "."))
	}
	sort.Strings(out)
	return out, failure
}

// TableSchema reports a table's columns, or reports that it is not there.
//
// "Not there" is a real answer and a common one: nothing in this platform
// created destination tables until now, so a contract naming one that does not
// exist is the ordinary state of a pipeline that has never run.
func TableSchema(ctx context.Context, cat catalog.Catalog, ident string) (fields []SchemaField, exists bool, err error) {
	tbl, err := cat.LoadTable(ctx, strings.Split(ident, "."))
	if err != nil {
		// The catalog answering "no such table" is not a failure of the call.
		if strings.Contains(strings.ToLower(err.Error()), "nosuchtable") ||
			strings.Contains(strings.ToLower(err.Error()), "does not exist") ||
			strings.Contains(strings.ToLower(err.Error()), "not found") {
			return nil, false, nil
		}
		return nil, false, fmt.Errorf("load table %s: %w", ident, err)
	}
	h := &Handle{Cat: cat, Tbl: tbl}
	return h.SchemaFields(), true, nil
}

// CreateFromParquet makes a table shaped to accept the file about to be
// written to it.
//
// The schema comes from the Parquet file rather than from the contract's source
// descriptors, because those describe where the data came from — `varchar(19)`,
// `display:cat0:x10` — and the table has to hold what the writer actually
// produced. Deriving it any other way would create a table the very next step
// then rejects, which is the failure this is meant to remove.
func CreateFromParquet(ctx context.Context, cat catalog.Catalog, ident, parquetPath string) error {
	f, err := os.Open(parquetPath)
	if err != nil {
		return fmt.Errorf("open %s to read its schema: %w", parquetPath, err)
	}
	defer f.Close()

	pf, err := file.NewParquetReader(f)
	if err != nil {
		return fmt.Errorf("read %s: %w", parquetPath, err)
	}
	defer pf.Close()

	reader, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return fmt.Errorf("read %s: %w", parquetPath, err)
	}
	sc, err := reader.Schema()
	if err != nil {
		return fmt.Errorf("schema of %s: %w", parquetPath, err)
	}
	// Nanosecond timestamps are downcast: Iceberg v2 stores microseconds, and
	// a table declared in nanoseconds is one the format cannot represent.
	schema, err := table.ArrowSchemaToIcebergWithFreshIDs(sc, true)
	if err != nil {
		return fmt.Errorf("convert %s schema for iceberg: %w", parquetPath, err)
	}
	return Create(ctx, cat, ident, schema)
}

// Create makes the table the contract describes.
//
// Deliberately explicit. Nothing here created tables before, and a run that
// invents one in a governed catalog because a name was mistyped is worse than
// a run that stops. The caller only reaches this when the contract says so.
func Create(ctx context.Context, cat catalog.Catalog, ident string, schema *iceberg.Schema) error {
	parts := strings.Split(ident, ".")
	if len(parts) < 2 {
		return fmt.Errorf("table %q needs a namespace: namespace.table", ident)
	}
	ns := table.Identifier(parts[:len(parts)-1])
	// The namespace may not exist either. Creating it is part of creating the
	// table someone asked for, and a catalog that already has it says so
	// rather than failing.
	if err := cat.CreateNamespace(ctx, ns, nil); err != nil {
		low := strings.ToLower(err.Error())
		if !strings.Contains(low, "exists") && !strings.Contains(low, "409") {
			return fmt.Errorf("create namespace %s: %w", strings.Join(ns, "."), err)
		}
	}
	if _, err := cat.CreateTable(ctx, parts, schema); err != nil {
		return fmt.Errorf("create table %s: %w", ident, err)
	}
	return nil
}
