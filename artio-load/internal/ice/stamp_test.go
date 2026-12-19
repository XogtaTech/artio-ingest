package ice

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// The rewrite is tested against a file this test writes, because that is the
// whole of what it has to be right about: a Parquet file with no field ids in
// it goes in, and one whose columns carry the table's ids — and the same
// values — comes out.

// branchRows is a stand-in for the extract's file: no field ids, and a masked
// phone number whose first character is three bytes, which is the value that
// found the truncation bug in iceberg-go and is worth carrying through here.
var branchRows = map[string][]string{
	"branch_id": {"B001", "B002", "B003"},
	"name":      {"Aldgate", "Bow", "Camden"},
	"phone":     {"••••1234", "••••9876", "••••4321"},
}

var branchColumns = []string{"branch_id", "name", "phone"}

// writeBranchParquet writes those rows, with the given ids on the columns
// ("" for a column with no id at all) and returns the path.
func writeBranchParquet(t *testing.T, ids map[string]string) string {
	t.Helper()
	fields := make([]arrow.Field, 0, len(branchColumns))
	for _, name := range branchColumns {
		f := arrow.Field{Name: name, Type: arrow.BinaryTypes.String, Nullable: true}
		if id := ids[name]; id != "" {
			f.Metadata = arrow.NewMetadata([]string{fieldIDMetaKey}, []string{id})
		}
		fields = append(fields, f)
	}
	sch := arrow.NewSchema(fields, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for i, name := range branchColumns {
		for _, v := range branchRows[name] {
			b.Field(i).(*array.StringBuilder).Append(v)
		}
	}
	rec := b.NewRecord()
	defer rec.Release()

	p := filepath.Join(t.TempDir(), "branch.parquet")
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(sch, f, parquet.NewWriterProperties(), pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	// w.Close() closes f with it, which is why f is not closed here.
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return p
}

// readBack returns the ids on a Parquet file's columns and its rows, keyed by
// column name.
func readBack(t *testing.T, r parquet.ReaderAtSeeker) (map[string]int, map[string][]string) {
	t.Helper()
	pf, err := file.NewParquetReader(noClose{r})
	if err != nil {
		t.Fatalf("read the rewritten file: %v", err)
	}
	defer pf.Close()
	rdr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		t.Fatalf("read the rewritten file: %v", err)
	}
	tbl, err := rdr.ReadTable(context.Background())
	if err != nil {
		t.Fatalf("read the rewritten file: %v", err)
	}
	defer tbl.Release()

	ids := map[string]int{}
	rows := map[string][]string{}
	for i, f := range tbl.Schema().Fields() {
		if id, ok := fieldID(f); ok {
			ids[f.Name] = id
		}
		col := tbl.Column(i).Data()
		for _, chunk := range col.Chunks() {
			s := chunk.(*array.String)
			for j := 0; j < s.Len(); j++ {
				rows[f.Name] = append(rows[f.Name], s.Value(j))
			}
		}
	}
	return ids, rows
}

// branchTable is the destination: ids that are not the file's column order,
// so a rewrite that numbered by position would be visibly wrong.
var branchTable = []SchemaField{
	{ID: 7, Name: "branch_id"},
	{ID: 3, Name: "name"},
	{ID: 11, Name: "phone"},
}

func TestStampWritesTheTablesFieldIDsAndKeepsTheRows(t *testing.T) {
	src := writeBranchParquet(t, nil)
	in, err := os.Open(src)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()

	missing, err := FieldIDsMissing(in)
	if err != nil {
		t.Fatalf("FieldIDsMissing: %v", err)
	}
	if !missing {
		t.Fatal("a file written without field ids was read as carrying them")
	}

	var out bytes.Buffer
	if err := StampFieldIDs(context.Background(), &out, in, branchTable); err != nil {
		t.Fatalf("StampFieldIDs: %v", err)
	}
	ids, rows := readBack(t, bytes.NewReader(out.Bytes()))
	for _, tf := range branchTable {
		if ids[tf.Name] != tf.ID {
			t.Errorf("%s carries id %d, want %d", tf.Name, ids[tf.Name], tf.ID)
		}
	}
	for _, name := range branchColumns {
		if strings.Join(rows[name], ",") != strings.Join(branchRows[name], ",") {
			t.Errorf("%s read back as %v, want %v", name, rows[name], branchRows[name])
		}
	}
	// And the rewritten file is one this loader would now accept as-is.
	stamped := filepath.Join(t.TempDir(), "stamped.parquet")
	if err := os.WriteFile(stamped, out.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := CheckFileFieldIDs(stamped, branchTable); err != nil {
		t.Errorf("the stamped file was refused by the id check: %v", err)
	}
	if missing, err := FieldIDsMissing(bytes.NewReader(out.Bytes())); err != nil || missing {
		t.Errorf("the stamped file still reads as having no ids (missing=%v, err=%v)", missing, err)
	}
}

func TestAFileThatAlreadyCarriesIDsIsNotRewritten(t *testing.T) {
	src := writeBranchParquet(t, map[string]string{"branch_id": "7", "name": "3", "phone": "11"})
	in, err := os.Open(src)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	missing, err := FieldIDsMissing(in)
	if err != nil {
		t.Fatalf("FieldIDsMissing: %v", err)
	}
	if missing {
		t.Fatal("a file carrying the table's ids was read as having none")
	}

	// The push asks the same question through the handle, and hands back the
	// opened file itself rather than a rewrite of it.
	h := unityLikeHandle(t, nil)
	body, stamped, err := h.SourceForPush(context.Background(), "branch.parquet", in)
	if err != nil {
		t.Fatalf("SourceForPush: %v", err)
	}
	defer body.Close()
	if stamped {
		t.Error("a file that already carries field ids was rewritten")
	}
	same, err := io.ReadAll(body)
	if err != nil {
		t.Fatal(err)
	}
	onDisk, err := os.ReadFile(src)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(same, onDisk) {
		t.Error("the pushed bytes are not the file's own")
	}
}

func TestAFileBoundForAMappedTableIsStampedToo(t *testing.T) {
	// A catalog that takes a name mapping still gets files that carry the
	// ids: Impala 4.5 reads a file without them as one migrated from Hive.
	src := writeBranchParquet(t, nil)
	in, err := os.Open(src)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()

	h := mappedHandle(t)
	body, stamped, err := h.SourceForPush(context.Background(), "branch.parquet", in)
	if err != nil {
		t.Fatalf("SourceForPush: %v", err)
	}
	defer body.Close()
	if !stamped {
		t.Fatal("a file without field ids, bound for a table with a name mapping, was pushed unchanged")
	}
	got, err := io.ReadAll(body)
	if err != nil {
		t.Fatal(err)
	}
	ids, _ := readBack(t, bytes.NewReader(got))
	for _, tf := range unityHandleTable {
		if ids[tf.Name] != tf.ID {
			t.Errorf("%s carries id %d, want %d", tf.Name, ids[tf.Name], tf.ID)
		}
	}
}

// The stamp changes the ids and nothing else the extract decided: the row
// groups and their rows, the codec, the footer's format version, the
// key-value metadata and every value.
func TestStampKeepsTheFilesLayout(t *testing.T) {
	sch := arrow.NewSchema([]arrow.Field{
		{Name: "branch_id", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "name", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "phone", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	p := filepath.Join(t.TempDir(), "groups.parquet")
	f, err := os.Create(p)
	if err != nil {
		t.Fatal(err)
	}
	props := parquet.NewWriterProperties(
		parquet.WithCompression(compress.Codecs.Zstd),
		parquet.WithVersion(parquet.V1_0),
		parquet.WithMaxRowGroupLength(3),
	)
	w, err := pqarrow.NewFileWriter(sch, f, props, pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.AppendKeyValueMetadata("artio.batch", "b-42"); err != nil {
		t.Fatal(err)
	}
	// Seven rows in groups of three: 3, 3, 1.
	for n := 0; n < 7; n++ {
		b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
		for i := range sch.Fields() {
			b.Field(i).(*array.StringBuilder).Append(fmt.Sprintf("%s-%d", sch.Field(i).Name, n))
		}
		rec := b.NewRecordBatch()
		if err := w.WriteBuffered(rec); err != nil {
			t.Fatal(err)
		}
		rec.Release()
		b.Release()
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	in, err := os.Open(p)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	var out bytes.Buffer
	if err := StampFieldIDs(context.Background(), &out, in, unityHandleTable); err != nil {
		t.Fatalf("StampFieldIDs: %v", err)
	}

	layout := func(r parquet.ReaderAtSeeker) (rows []int64, codec compress.Compression, v parquet.Version, kv string) {
		pf, err := file.NewParquetReader(r)
		if err != nil {
			t.Fatal(err)
		}
		md := pf.MetaData()
		for g := 0; g < md.NumRowGroups(); g++ {
			rows = append(rows, md.RowGroup(g).NumRows())
		}
		cc, err := md.RowGroup(0).ColumnChunk(0)
		if err != nil {
			t.Fatal(err)
		}
		if got := md.KeyValueMetadata().FindValue("artio.batch"); got != nil {
			kv = *got
		}
		return rows, cc.Compression(), md.Version(), kv
	}
	wantRows, wantCodec, wantV, wantKV := layout(in)
	gotRows, gotCodec, gotV, gotKV := layout(bytes.NewReader(out.Bytes()))
	if fmt.Sprint(gotRows) != fmt.Sprint(wantRows) || fmt.Sprint(wantRows) != "[3 3 1]" {
		t.Errorf("row groups %v, want %v ([3 3 1])", gotRows, wantRows)
	}
	if gotCodec != wantCodec || gotV != wantV || gotKV != wantKV || wantKV != "b-42" {
		t.Errorf("codec %v version %v metadata %q, want %v %v %q", gotCodec, gotV, gotKV, wantCodec, wantV, wantKV)
	}
	ids, values := readBack(t, bytes.NewReader(out.Bytes()))
	for _, tf := range unityHandleTable {
		if ids[tf.Name] != tf.ID {
			t.Errorf("%s carries id %d, want %d", tf.Name, ids[tf.Name], tf.ID)
		}
		if len(values[tf.Name]) != 7 || values[tf.Name][6] != tf.Name+"-6" {
			t.Errorf("%s values %v", tf.Name, values[tf.Name])
		}
	}
}

func TestSourceForPushStampsWhenTheTableHasNoOtherWayToNameColumns(t *testing.T) {
	src := writeBranchParquet(t, nil)
	in, err := os.Open(src)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()

	h := unityLikeHandle(t, nil)
	if !h.FileFieldIDsRequired() {
		t.Fatal("a table with no name mapping, and none coming, was said not to need field ids")
	}
	body, stamped, err := h.SourceForPush(context.Background(), "branch.parquet", in)
	if err != nil {
		t.Fatalf("SourceForPush: %v", err)
	}
	defer body.Close()
	if !stamped {
		t.Fatal("a file with no field ids was pushed unchanged to a table that needs them")
	}
	got, err := io.ReadAll(body)
	if err != nil {
		t.Fatalf("read the stamped push: %v", err)
	}
	ids, rows := readBack(t, bytes.NewReader(got))
	for _, tf := range unityHandleTable {
		if ids[tf.Name] != tf.ID {
			t.Errorf("%s carries id %d, want %d", tf.Name, ids[tf.Name], tf.ID)
		}
	}
	if len(rows["phone"]) != len(branchRows["phone"]) {
		t.Errorf("the stamped push carries %d phone values, want %d", len(rows["phone"]), len(branchRows["phone"]))
	}
}

func TestAColumnTheTableDoesNotHaveIsRefusedRatherThanGuessed(t *testing.T) {
	sch := arrow.NewSchema([]arrow.Field{
		{Name: "branch_id", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "loyalty_tier", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	_, err := schemaWithFieldIDs(sch, branchTable)
	if err == nil || !strings.Contains(err.Error(), "loyalty_tier") {
		t.Fatalf("a column the table does not have was stamped anyway: %v", err)
	}
}

func TestANestedColumnIsRefusedWithAMessageThatSaysSo(t *testing.T) {
	sch := arrow.NewSchema([]arrow.Field{
		{Name: "branch_id", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "name", Type: arrow.StructOf(
			arrow.Field{Name: "first", Type: arrow.BinaryTypes.String, Nullable: true}), Nullable: true},
	}, nil)
	_, err := schemaWithFieldIDs(sch, branchTable)
	if err == nil || !strings.Contains(err.Error(), "nested") || !strings.Contains(err.Error(), "name") {
		t.Fatalf("a nested column was stamped rather than refused: %v", err)
	}
}

func TestStampKeepsWhateverElseAFieldsMetadataSaid(t *testing.T) {
	sch := arrow.NewSchema([]arrow.Field{{
		Name: "phone", Type: arrow.BinaryTypes.String, Nullable: true,
		Metadata: arrow.NewMetadata(
			[]string{fieldIDMetaKey, "artio.classification"}, []string{"-1", "pii"}),
	}}, nil)
	out, err := schemaWithFieldIDs(sch, []SchemaField{{ID: 11, Name: "phone"}})
	if err != nil {
		t.Fatal(err)
	}
	f := out.Field(0)
	if id, ok := fieldID(f); !ok || id != 11 {
		t.Errorf("phone carries %v (present=%v), want 11", id, ok)
	}
	if v, ok := f.Metadata.GetValue("artio.classification"); !ok || v != "pii" {
		t.Errorf("the field's other metadata did not survive: %q (present=%v)", v, ok)
	}
	if got := f.Metadata.FindKey(fieldIDMetaKey); got < 0 {
		t.Error("the id was not written")
	}
	if strconv.Itoa(11) != f.Metadata.Values()[f.Metadata.FindKey(fieldIDMetaKey)] {
		t.Error("the -1 the file arrived with was kept instead of being replaced")
	}
}
