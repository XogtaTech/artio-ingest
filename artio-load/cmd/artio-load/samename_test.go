package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
)

// extractFile writes one batch's Parquet file and the input manifest an
// extract writes beside it, and returns the manifest's path.
func extractFile(t *testing.T, path string, ids []int64, names []string) string {
	t.Helper()
	sc := arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.PrimitiveTypes.Int64, Nullable: true},
		{Name: "name", Type: arrow.BinaryTypes.String, Nullable: true},
		{Name: "day", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, sc)
	defer b.Release()
	b.Field(0).(*array.Int64Builder).AppendValues(ids, nil)
	b.Field(1).(*array.StringBuilder).AppendValues(names, nil)
	for range ids {
		b.Field(2).(*array.StringBuilder).Append("2026-12-18")
	}
	rec := b.NewRecord()
	defer rec.Release()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(sc, f, parquet.NewWriterProperties(parquet.WithDictionaryDefault(false)),
		pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	m := map[string]any{
		"manifest_version": "1", "tool": "artio-extract", "mode": "append", "table": "raw.people",
		"output": map[string]any{
			"path": path, "bytes": len(data), "rows": len(ids),
			"sha256": "sha256:" + hex.EncodeToString(sum[:]),
		},
		"schema": map[string]any{
			"fields": []map[string]any{
				{"name": "id", "type": "int64", "nullable": true},
				{"name": "name", "type": "string", "nullable": true},
				{"name": "day", "type": "string", "nullable": true},
			},
			"fingerprint": "sha256:people",
		},
	}
	mb, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	mp := path + ".manifest.json"
	if err := os.WriteFile(mp, mb, 0o600); err != nil {
		t.Fatal(err)
	}
	return mp
}

// Two batches whose files have the same name must both land, whatever their
// sizes. The loader took an object of the same name and size at the
// destination for the file itself and did not push it; with a different size
// it overwrote it, though an earlier snapshot still referenced it.
//
// A snapshot load shows the silent keep: the day's second load, a corrected
// extract under the same file name and size, removed the day's file and added
// "its" file back — the first load's bytes, never replaced — and exited 0 with
// the first load's rows in the table. An append of the same shape referenced
// the first batch's file a second time (or rewrote it under the first
// snapshot, with another size) and failed only because iceberg-go refuses a
// duplicate path in one table.
func TestBatchesWithTheSameFileNameBothLand(t *testing.T) {
	for _, tc := range []struct {
		name     string
		mode     string
		second   []string // the second batch's names: same length as the first's, or not
		sameSize bool
		want     []int64
	}{
		{"append, same size", "append", []string{"dd", "ee", "ff"}, true, []int64{1, 2, 3, 4, 5, 6}},
		{"append, another size", "append", []string{"dddddddd", "eeeeeeee", "ffffffff"}, false, []int64{1, 2, 3, 4, 5, 6}},
		{"snapshot of one day twice, same size", "snapshot", []string{"dd", "ee", "ff"}, true, []int64{4, 5, 6}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			b1 := extractFile(t, filepath.Join(dir, "run1", "extract.parquet"), []int64{1, 2, 3}, []string{"aa", "bb", "cc"})
			b2 := extractFile(t, filepath.Join(dir, "run2", "extract.parquet"), []int64{4, 5, 6}, tc.second)
			s1, _ := os.Stat(filepath.Join(dir, "run1", "extract.parquet"))
			s2, _ := os.Stat(filepath.Join(dir, "run2", "extract.parquet"))
			if (s1.Size() == s2.Size()) != tc.sameSize {
				t.Fatalf("fixture sizes %d and %d do not make the case %q", s1.Size(), s2.Size(), tc.name)
			}

			catalogURI := "file:" + filepath.Join(dir, "catalog.db")
			props := "sql.driver=sqlite,sql.dialect=sqlite,warehouse=file://" + filepath.Join(dir, "warehouse")
			for i, m := range []string{b1, b2} {
				args := []string{"-catalog-provider", "sql", "-catalog-uri", catalogURI,
					"-catalog-props", props, "-table", "raw.people", "-input-manifest", m,
					"-object-prefix", "@table"}
				if i == 0 {
					args = append(args, "-create-if-absent")
				}
				run := runAppend
				if tc.mode == "snapshot" {
					run = runSnapshot
					args = append(args, "-partition-column", "day", "-partition-value", "2026-12-18")
				}
				if rc := run(args); rc != 0 {
					t.Fatalf("batch %d: %s exited %d", i+1, tc.mode, rc)
				}
			}

			h, err := ice.Open(context.Background(), "sql", catalogURI, "raw.people", map[string]string{
				"sql.driver": "sqlite", "sql.dialect": "sqlite",
				"warehouse": "file://" + filepath.Join(dir, "warehouse"),
			})
			if err != nil {
				t.Fatal(err)
			}
			tbl, err := h.Tbl.Scan().ToArrowTable(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			defer tbl.Release()
			var ids []int64
			for _, c := range tbl.Column(tbl.Schema().FieldIndices("id")[0]).Data().Chunks() {
				ids = append(ids, c.(*array.Int64).Int64Values()...)
			}
			slices.Sort(ids)
			if !slices.Equal(ids, tc.want) {
				t.Errorf("table holds ids %v, want %v: one batch's file stood in for the other's", ids, tc.want)
			}
		})
	}
}

// The extract mirrored its file to where the table keeps its data, and that
// file carries no Iceberg field ids. It is not committed as it is: every file
// a table references carries the ids (ice.FileFieldIDsRequired), so a stamped
// copy lands beside it under a name its content makes unique, and the copy is
// what the table references. The mirror is left exactly as it was.
func TestAnUnstampedFileAlreadyLandedGetsAStampedCopyBesideIt(t *testing.T) {
	dir := t.TempDir()
	src := filepath.Join(dir, "run1", "extract.parquet")
	m := extractFile(t, src, []int64{1, 2, 3}, []string{"aa", "bb", "cc"})
	data, err := os.ReadFile(src)
	if err != nil {
		t.Fatal(err)
	}
	landed := filepath.Join(dir, "warehouse", "raw.db", "people", "data")
	if err := os.MkdirAll(landed, 0o755); err != nil {
		t.Fatal(err)
	}
	mirror := filepath.Join(landed, "extract.parquet")
	if err := os.WriteFile(mirror, data, 0o600); err != nil {
		t.Fatal(err)
	}

	catalogURI := "file:" + filepath.Join(dir, "catalog.db")
	if rc := runAppend([]string{"-catalog-provider", "sql", "-catalog-uri", catalogURI,
		"-catalog-props", "sql.driver=sqlite,sql.dialect=sqlite,warehouse=file://" + filepath.Join(dir, "warehouse"),
		"-table", "raw.people", "-input-manifest", m, "-object-prefix", "@table", "-create-if-absent"}); rc != 0 {
		t.Fatalf("append exited %d", rc)
	}
	if after, err := os.ReadFile(mirror); err != nil || !bytes.Equal(after, data) {
		t.Errorf("the mirrored file was changed (err %v)", err)
	}
	h, err := ice.Open(context.Background(), "sql", catalogURI, "raw.people", map[string]string{
		"sql.driver": "sqlite", "sql.dialect": "sqlite",
		"warehouse": "file://" + filepath.Join(dir, "warehouse"),
	})
	if err != nil {
		t.Fatal(err)
	}
	files, err := h.PlanDataFiles(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 1 || files[0].RecordCount != 3 ||
		strings.HasSuffix(files[0].Path, "/extract.parquet") ||
		!strings.Contains(files[0].Path, "/raw.db/people/data/extract-") {
		t.Fatalf("the table references %+v, want one stamped copy beside the mirror", files)
	}
	f, err := os.Open(strings.TrimPrefix(files[0].Path, "file://"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if missing, err := ice.FieldIDsMissing(f); err != nil || missing {
		t.Errorf("the referenced file carries no field ids (err %v)", err)
	}
}

// The extract wrote its file straight into the table's data directory, so the
// file is already where it would be pushed to. It is still not committed
// without field ids: a stamped copy lands beside it.
func TestAFileWrittenWhereTheTableKeepsItsDataIsStampedBesideIt(t *testing.T) {
	dir := t.TempDir()
	landed := filepath.Join(dir, "warehouse", "raw.db", "people", "data")
	src := filepath.Join(landed, "extract.parquet")
	m := extractFile(t, src, []int64{1, 2}, []string{"aa", "bb"})

	catalogURI := "file:" + filepath.Join(dir, "catalog.db")
	if rc := runAppend([]string{"-catalog-provider", "sql", "-catalog-uri", catalogURI,
		"-catalog-props", "sql.driver=sqlite,sql.dialect=sqlite,warehouse=file://" + filepath.Join(dir, "warehouse"),
		"-table", "raw.people", "-input-manifest", m, "-object-prefix", "@table", "-create-if-absent"}); rc != 0 {
		t.Fatalf("append exited %d", rc)
	}
	h, err := ice.Open(context.Background(), "sql", catalogURI, "raw.people", map[string]string{
		"sql.driver": "sqlite", "sql.dialect": "sqlite",
		"warehouse": "file://" + filepath.Join(dir, "warehouse"),
	})
	if err != nil {
		t.Fatal(err)
	}
	files, err := h.PlanDataFiles(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 1 || files[0].RecordCount != 2 || strings.HasSuffix(files[0].Path, "/extract.parquet") {
		t.Fatalf("the table references %+v, want one stamped copy beside the extract's file", files)
	}
	f, err := os.Open(strings.TrimPrefix(files[0].Path, "file://"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if missing, err := ice.FieldIDsMissing(f); err != nil || missing {
		t.Errorf("the referenced file carries no field ids (err %v)", err)
	}
}
