package ice

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/metadata"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// Stamping a batch's files with the table's field ids, on the way out.
//
// A reader names a data file's columns one of two ways: by the Iceberg field
// ids written into the Parquet schema, or — for a file that has none —
// through the table's name mapping. The spec expects data files to carry the
// ids; the mapping is the fallback for files written before the table
// existed (a table migrated from Hive). The extract's files carry none, so
// every file is given them as it is pushed, whatever the catalog:
//
//   - Unity Catalog refuses the mapping (see SuppressDefaultNameMapping in
//     Open), and without ids every Databricks query fails with "Spark read
//     schema expects field Ids, but Parquet file schema doesn't contain any
//     field Ids".
//   - Impala 4.5 (Cloudera Base 7.3.5) treats a file without ids as a
//     migrated one, and refuses it in a partitioned table whose partition
//     column is inside the file ("Migrated file ... has unexpected schema or
//     partitioning").
//
// The rewrite changes nothing else: the same row groups, codec, footer
// version and key-value metadata, with each column carrying the id the
// destination table gives that name. A file that already carries ids is
// pushed untouched.

// fieldIDMetaKey is the Arrow field-metadata key that pqarrow reads a
// Parquet field id from, and writes one to.
const fieldIDMetaKey = "PARQUET:field_id"

const (
	// Rows read per batch. Bounded on purpose: this runs on the source
	// system, next to somebody's database, and the whole reason the push is
	// streamed is that it must not cost as much RAM as the extract is large.
	stampBatchRows = 16 << 10
	// Rows per row group of the rewritten file, so the output looks like a
	// file somebody would have written rather than a chain of tiny groups.
	stampRowGroupRows = 128 << 10
)

// FileFieldIDsRequired reports whether files committed to this table have to
// carry Iceberg field ids of their own: for every table. The name mapping
// iceberg-go writes (on every catalog but Unity) stays as the fallback the
// spec makes it, not as the way the extract's files are read.
func (h *Handle) FileFieldIDsRequired() bool {
	return h != nil && h.Tbl != nil
}

// noClose hides an io.Closer from the Parquet reader.
//
// file.Reader.Close closes whatever it was handed if it can, and what it is
// handed here is the caller's open source file — which the caller still has
// to read from, and still has to close itself. The wrapper's method set is
// the two methods the reader needs and nothing else.
type noClose struct{ parquet.ReaderAtSeeker }

// FieldIDsMissing reports whether the Parquet in r carries no Iceberg field
// ids at all, and leaves r rewound for whoever reads it next.
//
// A file that carries them is left alone: they came from a writer that knew
// this table (CheckFileFieldIDs is what refuses the ones that did not), and
// rewriting it would only be a chance to disagree.
func FieldIDsMissing(r parquet.ReaderAtSeeker) (bool, error) {
	sch, err := parquetSchema(r)
	if err != nil {
		return false, err
	}
	for _, f := range sch.Fields() {
		if _, ok := fieldID(f); ok {
			return false, nil
		}
	}
	return true, nil
}

// StampFieldIDs streams the Parquet in r to w, giving every column the
// destination table's field id for its name.
//
// Row group by row group, batch by batch: neither the file that is read nor
// the file that is written is ever held whole.
func StampFieldIDs(ctx context.Context, w io.Writer, r parquet.ReaderAtSeeker, fields []SchemaField) error {
	if _, err := r.Seek(0, io.SeekStart); err != nil {
		return fmt.Errorf("rewind the file to stamp its field ids: %w", err)
	}
	pf, err := file.NewParquetReader(noClose{r})
	if err != nil {
		return fmt.Errorf("read the file to stamp its field ids: %w", err)
	}
	defer pf.Close()
	rdr, err := pqarrow.NewFileReader(pf,
		pqarrow.ArrowReadProperties{BatchSize: stampBatchRows}, memory.DefaultAllocator)
	if err != nil {
		return fmt.Errorf("read the file to stamp its field ids: %w", err)
	}
	sch, err := rdr.Schema()
	if err != nil {
		return fmt.Errorf("schema of the file to stamp: %w", err)
	}
	stamped, err := schemaWithFieldIDs(sch, fields)
	if err != nil {
		return err
	}
	// The rewrite is a rewrite, not a re-encoding decision: the file keeps
	// the compression and the footer's format version it arrived with, its
	// row groups, and its key-value metadata, so the only difference is the
	// ids.
	md := pf.MetaData()
	maxRows := int64(stampRowGroupRows)
	for g := 0; g < md.NumRowGroups(); g++ {
		if n := md.RowGroup(g).NumRows(); n > maxRows {
			maxRows = n
		}
	}
	props := parquet.NewWriterProperties(
		parquet.WithCompression(sourceCompression(md)),
		parquet.WithVersion(md.Version()),
		parquet.WithMaxRowGroupLength(maxRows),
	)
	fw, err := pqarrow.NewFileWriter(stamped, w, props, pqarrow.DefaultWriterProps())
	if err != nil {
		return fmt.Errorf("write the stamped file: %w", err)
	}
	if kv := md.KeyValueMetadata(); kv != nil {
		for i, k := range kv.Keys() {
			// The Arrow schema pqarrow may have stored is the one without
			// ids; the Parquet schema is what carries them.
			if k == "ARROW:schema" {
				continue
			}
			if err := fw.AppendKeyValueMetadata(k, kv.Values()[i]); err != nil {
				return fmt.Errorf("write the stamped file: %w", err)
			}
		}
	}
	for g := 0; g < md.NumRowGroups(); g++ {
		if g > 0 {
			fw.NewBufferedRowGroup()
		}
		if err := copyRowGroup(ctx, rdr, g, stamped, fw); err != nil {
			return err
		}
	}
	if err := fw.Close(); err != nil {
		return fmt.Errorf("write the stamped file: %w", err)
	}
	return nil
}

// copyRowGroup writes row group g of rdr into fw's current row group, under
// the stamped schema.
func copyRowGroup(ctx context.Context, rdr *pqarrow.FileReader, g int, stamped *arrow.Schema, fw *pqarrow.FileWriter) error {
	rr, err := rdr.GetRecordReader(ctx, nil, []int{g})
	if err != nil {
		return fmt.Errorf("read the file to stamp its field ids: %w", err)
	}
	defer rr.Release()
	for {
		rec, err := rr.Read()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read the file to stamp its field ids: %w", err)
		}
		// The batch arrives under the schema it was read with; the writer
		// wants its own, which is the same columns with the ids on them.
		out := array.NewRecordBatch(stamped, rec.Columns(), rec.NumRows())
		err = fw.WriteBuffered(out)
		out.Release()
		if err != nil {
			return fmt.Errorf("write the stamped file: %w", err)
		}
	}
}

// StampedFieldIDs returns a reader over the file in r rewritten with the
// table's field ids, so a caller can hand it straight to an upload.
//
// The rewrite runs beside the upload and the bytes pass through a pipe: the
// stamped copy is never assembled anywhere, which is the same promise the
// push itself makes. The caller closes the reader; closing it early stops the
// rewrite rather than leaving it blocked on a reader that has gone.
func StampedFieldIDs(ctx context.Context, r parquet.ReaderAtSeeker, fields []SchemaField) io.ReadCloser {
	pr, pw := io.Pipe()
	go func() {
		pw.CloseWithError(StampFieldIDs(ctx, pw, r, fields))
	}()
	return pr
}

// SourceForPush prepares one of a batch's files for the upload: the file
// itself, or a rewrite of it carrying the destination table's field ids.
//
// Both halves of the question are asked here, and both have to be true before
// anything is rewritten — the table has no other way to name a file's columns
// (FileFieldIDsRequired), and this file carries no ids to name them with. A
// file that already has them, and every table whose name mapping does the
// naming, take the same path they always have: the opened file, straight
// through to the push.
//
// The returned reader is always closed by the caller; closing the stamped one
// is what stops the rewrite if the push gives up early.
func (h *Handle) SourceForPush(ctx context.Context, name string, f io.Reader) (io.ReadCloser, bool, error) {
	if !h.FileFieldIDsRequired() {
		return io.NopCloser(f), false, nil
	}
	seekable, ok := f.(parquet.ReaderAtSeeker)
	if !ok {
		return nil, false, fmt.Errorf(
			"FIELD_ID_STAMP: %s must carry Iceberg field ids before this table will read it, and "+
				"it was opened from a store that will not seek in it (%T), so it cannot be read to "+
				"find out. Land the file on this machine, or on a store that supports random reads, "+
				"and push it from there.", name, f)
	}
	missing, err := FieldIDsMissing(seekable)
	if err != nil {
		return nil, false, fmt.Errorf(
			"FIELD_ID_STAMP: %s must carry Iceberg field ids before this table will read it: %w", name, err)
	}
	if !missing {
		return io.NopCloser(f), false, nil
	}
	return StampedFieldIDs(ctx, seekable, h.SchemaFields()), true, nil
}

// parquetSchema reads the Arrow view of a Parquet file's schema, and rewinds
// what it read it from.
func parquetSchema(r parquet.ReaderAtSeeker) (*arrow.Schema, error) {
	if _, err := r.Seek(0, io.SeekStart); err != nil {
		return nil, fmt.Errorf("rewind the file to read its schema: %w", err)
	}
	pf, err := file.NewParquetReader(noClose{r})
	if err != nil {
		return nil, fmt.Errorf("read the file's schema: %w", err)
	}
	defer pf.Close()
	rdr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return nil, fmt.Errorf("read the file's schema: %w", err)
	}
	sch, err := rdr.Schema()
	if err != nil {
		return nil, fmt.Errorf("read the file's schema: %w", err)
	}
	// Rewound for whoever reads it next: the push, or the rewrite.
	if _, err := r.Seek(0, io.SeekStart); err != nil {
		return nil, fmt.Errorf("rewind the file after reading its schema: %w", err)
	}
	return sch, nil
}

// fieldID reads a field's Iceberg id out of its Arrow metadata. A file
// written without ids still comes back carrying -1, which is the absence of
// an id rather than an id.
func fieldID(f arrow.Field) (int, bool) {
	raw, has := f.Metadata.GetValue(fieldIDMetaKey)
	if !has {
		return 0, false
	}
	id, err := strconv.Atoi(raw)
	if err != nil || id < 0 {
		return 0, false
	}
	return id, true
}

// schemaWithFieldIDs is the file's schema with the table's id on every
// column.
//
// Flat only, deliberately. A nested column's leaves have ids of their own on
// the table and no name in the file that says which is which without walking
// both schemas in step, and a wrong id is worse than no id: it names a
// different column, silently. Nothing this loader has ever extracted is
// nested, so the case is refused by name rather than guessed at.
func schemaWithFieldIDs(sch *arrow.Schema, fields []SchemaField) (*arrow.Schema, error) {
	byName := make(map[string]int, len(fields))
	for _, tf := range fields {
		byName[strings.ToUpper(tf.Name)] = tf.ID
	}
	out := make([]arrow.Field, 0, len(sch.Fields()))
	var nested, unknown []string
	for _, f := range sch.Fields() {
		if arrow.IsNested(f.Type.ID()) {
			nested = append(nested, f.Name)
			continue
		}
		id, known := byName[strings.ToUpper(f.Name)]
		if !known {
			unknown = append(unknown, f.Name)
			continue
		}
		out = append(out, withFieldID(f, id))
	}
	if len(nested) > 0 {
		sort.Strings(nested)
		return nil, fmt.Errorf(
			"FIELD_ID_STAMP: this table's files must carry Iceberg field ids, and %s %s nested; "+
				"stamping ids into nested columns is not implemented, so the file cannot be made "+
				"readable here. Write the file with the table's field ids in it, or land it on a "+
				"catalog that accepts a name mapping.",
			strings.Join(nested, ", "), plural(len(nested), "is", "are"))
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return nil, fmt.Errorf(
			"FIELD_ID_STAMP: this table's files must carry Iceberg field ids, and the table has no "+
				"column named %s, so there is no id to give %s. Evolve the table first, or drop the "+
				"column from the extract.",
			strings.Join(unknown, ", "), plural(len(unknown), "it", "them"))
	}
	return arrow.NewSchema(out, metadataOrNil(sch.Metadata())), nil
}

func plural(n int, one, many string) string {
	if n == 1 {
		return one
	}
	return many
}

// withFieldID returns f carrying id, keeping whatever else its metadata said
// and replacing any id already there.
func withFieldID(f arrow.Field, id int) arrow.Field {
	keys := []string{fieldIDMetaKey}
	values := []string{strconv.Itoa(id)}
	for i, k := range f.Metadata.Keys() {
		if k == fieldIDMetaKey {
			continue
		}
		keys = append(keys, k)
		values = append(values, f.Metadata.Values()[i])
	}
	f.Metadata = arrow.NewMetadata(keys, values)
	return f
}

func metadataOrNil(md arrow.Metadata) *arrow.Metadata {
	if md.Len() == 0 {
		return nil
	}
	return &md
}

// sourceCompression is the codec the file arrived in, read off its first
// column chunk. Snappy when the file says nothing, which is what a Parquet
// writer with no opinion picks.
func sourceCompression(md *metadata.FileMetaData) compress.Compression {
	if md == nil || md.NumRowGroups() == 0 {
		return compress.Codecs.Snappy
	}
	rg := md.RowGroup(0)
	if rg.NumColumns() == 0 {
		return compress.Codecs.Snappy
	}
	col, err := rg.ColumnChunk(0)
	if err != nil {
		return compress.Codecs.Snappy
	}
	return col.Compression()
}
