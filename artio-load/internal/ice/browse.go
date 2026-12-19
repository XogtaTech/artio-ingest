package ice

import (
	"context"
	"fmt"
	"io"
	"io/fs"
	"os"
	"sort"
	"strings"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	iceio "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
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
	awsEnvFrom(p)
	cat, isBigLake, err := openBigLake(ctx, "artio-load", p)
	if err != nil {
		return nil, err
	}
	if isBigLake {
		return cat, nil
	}
	cat, err = catalog.Load(ctx, "artio-load", p)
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
		if IsTableNotFound(err) {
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
//
// props are the catalog's properties: a file that landed on an object store is
// read through the FileIO they configure (see openLanded).
func CreateFromParquet(ctx context.Context, cat catalog.Catalog, props map[string]string, ident, parquetPath string) error {
	return createFromParquet(ctx, cat, props, ident, parquetPath, "")
}

func createFromParquet(ctx context.Context, cat catalog.Catalog, props map[string]string, ident, parquetPath, partitionColumn string) error {
	f, err := openLanded(ctx, props, parquetPath)
	if err != nil {
		return fmt.Errorf("cannot create %s: open %s to read its schema: %w", ident, parquetPath, err)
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
	if partitionColumn == "" {
		return Create(ctx, cat, ident, schema)
	}
	spec, err := IdentitySpec(schema, partitionColumn)
	if err != nil {
		return err
	}
	return Create(ctx, cat, ident, schema, catalog.WithPartitionSpec(&spec))
}

// CreateFromParquetPartitioned is CreateFromParquet with an identity
// partition on one column: the table a daily snapshot lands in, one
// partition per business day.
func CreateFromParquetPartitioned(ctx context.Context, cat catalog.Catalog, props map[string]string, ident, parquetPath, partitionColumn string) error {
	return createFromParquet(ctx, cat, props, ident, parquetPath, partitionColumn)
}

// IdentitySpec is a partition spec with one identity field on column.
func IdentitySpec(schema *iceberg.Schema, column string) (iceberg.PartitionSpec, error) {
	f, ok := schema.FindFieldByName(column)
	if !ok {
		return iceberg.PartitionSpec{}, fmt.Errorf("partition column %q is not in the written schema", column)
	}
	return iceberg.NewPartitionSpec(iceberg.PartitionField{
		SourceIDs: []int{f.ID}, FieldID: 1000, Name: column, Transform: iceberg.IdentityTransform{},
	}), nil
}

// localFile turns a landed path into something os.Open accepts, or reports
// that it cannot.
//
// A landed prefix is a URI — the runner writes file:///... — and passing that
// to os.Open looks for a directory literally named "file:". The extract had
// already written 2000 rows correctly when this first surfaced; only the
// table creation failed, which made it read like a catalog problem.
func localFile(p string) (string, bool) {
	switch {
	case strings.HasPrefix(p, "file://"):
		return strings.TrimPrefix(p, "file://"), true
	case strings.Contains(p, "://"):
		return "", false // s3://, gs://, abfss:// — an object store: see openLanded
	}
	return p, true
}

// landedFile is what the Parquet reader needs of a landed file, whichever
// filesystem it is on: an *os.File for a local prefix, the FileIO's File for
// an object store.
type landedFile interface {
	io.ReaderAt
	io.ReadSeeker
	io.Closer
}

// openLanded opens a landed file for reading, wherever it landed.
//
// A local prefix is opened directly. An object-store prefix — gs://, s3://,
// abfss://, wasbs:// — is opened through the FileIO iceberg-go registers for
// the scheme (the gocloud import in ice.go), configured by the same catalog
// properties the table's own FileIO reads: gcs.*, s3.*, adls.*. Azure with no
// adls.* property falls through to DefaultAzureCredential, the identity of
// the pod or the developer's login. This used to be refused for every remote
// scheme, which made -create-if-absent work only when the extract ran beside
// the loader and its file was still on this machine.
func openLanded(ctx context.Context, props map[string]string, p string) (landedFile, error) {
	if local, ok := localFile(p); ok {
		f, err := os.Open(local)
		if err != nil {
			return nil, err
		}
		return f, nil
	}
	fs, err := iceio.LoadFS(ctx, fileIOProps(props), p)
	if err != nil {
		return nil, fmt.Errorf("file io for %s: %w", p, err)
	}
	return fs.Open(ctx, p)
}

// OpenSource opens one of a batch's files where the batch actually holds it,
// and reports its size.
//
// The batch is not always on this machine and not always where the table is.
// A further catalog is told about a copy that was landed on another cloud
// entirely, and a Unity managed table will only accept files under the
// location Unity assigned — so the file has to be read from wherever it is
// and written to where the table wants it, through two different FileIOs.
// This is the reading half; Handle.WriteFrom is the writing half.
//
// The size is -1 when the store will not say. A caller comparing it against
// what is already at the destination must treat that as "cannot tell" rather
// than as a mismatch.
func OpenSource(ctx context.Context, props map[string]string, path string) (io.ReadCloser, int64, error) {
	f, err := openLanded(ctx, props, path)
	if err != nil {
		return nil, 0, err
	}
	// Asserted rather than required of landedFile: an *os.File and the
	// FileIO's File both have it, and a store that does not is answered with
	// "cannot tell" instead of a failure to open.
	size := int64(-1)
	if s, ok := f.(interface{ Stat() (fs.FileInfo, error) }); ok {
		if st, serr := s.Stat(); serr == nil {
			size = st.Size()
		}
	}
	return f, size, nil
}

// fileIOProps is props as the FileIO wants them: the BigLake catalog's key
// file doubles as the GCS key, the way openBigLake seeds it for the table's
// own FileIO, so a landed gs:// file is read with the same credentials.
func fileIOProps(props map[string]string) map[string]string {
	out := make(map[string]string, len(props)+1)
	for k, v := range props {
		out[k] = v
	}
	if key := out["gcp.credentials-file"]; key != "" && out["gcs.keypath"] == "" && out["gcs.jsonkey"] == "" {
		out["gcs.keypath"] = key
	}
	return out
}

// Create makes the table the contract describes.
//
// Deliberately explicit. Nothing here created tables before, and a run that
// invents one in a governed catalog because a name was mistyped is worse than
// a run that stops. The caller only reaches this when the contract says so.
func Create(ctx context.Context, cat catalog.Catalog, ident string, schema *iceberg.Schema, opts ...catalog.CreateTableOpt) error {
	parts := strings.Split(ident, ".")
	if len(parts) < 2 {
		return fmt.Errorf("table %q needs a namespace: namespace.table", ident)
	}
	ns := table.Identifier(parts[:len(parts)-1])
	// The namespace may not exist either. Creating it is part of creating the
	// table someone asked for, and a catalog that already has it says so
	// rather than failing.
	// Asked before created: a principal allowed to use a database and not
	// to make one — the least privilege a governed catalog hands out — was
	// refused here on a database that already existed, because the create
	// came first and its refusal was not "exists".
	present, err := cat.CheckNamespaceExists(ctx, ns)
	if err != nil {
		return fmt.Errorf("check namespace %s: %w", strings.Join(ns, "."), err)
	}
	if !present {
		// An empty property map, not a nil one: nil goes out as JSON null,
		// and Polaris reads a null property set as a custom, empty location
		// and refuses the namespace.
		if err := cat.CreateNamespace(ctx, ns, iceberg.Properties{}); err != nil {
			low := strings.ToLower(err.Error())
			if !strings.Contains(low, "exists") && !strings.Contains(low, "409") {
				// Pipelines that start together on a new namespace all find
				// it missing and all create it; the losers' refusals are not
				// always "exists" (the Iceberg REST fixture answers with the
				// SQL error of its duplicate insert). What matters is whether
				// the namespace is there now: if it is, another run made it.
				if again, cerr := cat.CheckNamespaceExists(ctx, ns); cerr != nil || !again {
					return fmt.Errorf("create namespace %s: %w", strings.Join(ns, "."), err)
				}
			}
		}
	}
	opts = append([]catalog.CreateTableOpt{catalog.WithProperties(CreateProperties())}, opts...)
	if _, err := cat.CreateTable(ctx, parts, schema, opts...); err != nil {
		return fmt.Errorf("create table %s: %w", ident, err)
	}
	return nil
}

// CreateProperties are the table properties a table this loader creates
// starts with: how every Parquet file Iceberg itself writes into it is encoded.
//
// The files the extract lands are Snappy. The files a commit writes on its
// own — the rewritten survivors of a copy-on-write upsert, the delete files
// of a merge-on-read one — follow write.parquet.compression-codec, whose
// default in iceberg-go (as in Iceberg Java from 1.4) is zstd. Readers built
// on Hadoop's codecs decode ZSTD only through libhadoop's native zstd, which
// Apache Hadoop 3.1 (the HDFS of Cloudera CDP 7.1.9) does not always carry:
// Hive 3.1.3 read the 5 Snappy rows of an upserted table and failed on the 4
// rewritten ones with "native zStandard library not available". Snappy is
// read by every engine the platform supports, so a table gets one codec.
//
// The format version is left to iceberg-go, whose default is 2 — the version
// Iceberg 1.3 (CDP 7.1.9) reads and writes. A test holds it there.
func CreateProperties() iceberg.Properties {
	return iceberg.Properties{
		table.ParquetCompressionKey:       "snappy",
		table.DeleteParquetCompressionKey: "snappy",
		table.ParquetPageVersionKey:       "1",
		table.DeleteParquetPageVersionKey: "1",
	}
}
