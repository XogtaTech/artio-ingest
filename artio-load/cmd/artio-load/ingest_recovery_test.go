package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	icecatalog "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/hadoop"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
)

// The states of an ingest run, and what a rerun does from each of them.
//
// #56 stopped a single catalog's commit half way. This is the layer above:
// one batch goes into the destination catalog and then into every mirror
// catalog the contract names, each as its own artio-load process against its
// own catalog. The run's durable states are therefore per catalog:
//
//	S0 --[commit into the destination]--> S1 --[commit into mirror 1]--> S2 ... --> Sn --[run recorded]--> done
//
// Every cut between them is a real one: the steps are separate processes, so
// the machine can stop between any two and the run manifest is written last
// of all. The recovery contract is that re-running converges — each catalog
// ends up with the batch exactly once, whichever cut was taken.
//
// The guard that has to deliver this is BatchAlreadyApplied, and what makes it
// work across a fan-out is that its state lives in the same place as the
// effect it guards: the destination's snapshot history answers for the
// destination, each mirror's for itself. A run-level "already did this" flag
// would have skipped the mirrors that never got the batch.

var errCut = errors.New("interrupted: the process died here")

// lake builds an empty table in its own warehouse and returns a handle on it.
// Each call is an independent catalog — which is what a mirror is.
func lake(t *testing.T, name string) *ice.Handle {
	t.Helper()
	ctx := context.Background()
	warehouse := t.TempDir()

	cat, err := icecatalog.Load(ctx, name, iceberg.Properties{
		"type": "hadoop", "warehouse": warehouse,
	})
	if err != nil {
		t.Fatal(err)
	}
	schema := iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.String},
		iceberg.NestedField{ID: 2, Name: "day", Type: iceberg.PrimitiveTypes.String},
	)
	if err := cat.CreateNamespace(ctx, table.Identifier{"raw"}, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := cat.CreateTable(ctx, table.Identifier{"raw", "ledger"}, schema); err != nil {
		t.Fatal(err)
	}
	h, err := ice.Open(ctx, "hadoop", "", "raw.ledger", map[string]string{"warehouse": warehouse})
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func ledgerSchema() *arrow.Schema {
	return arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.BinaryTypes.String, Nullable: true,
			Metadata: arrow.NewMetadata([]string{"PARQUET:field_id"}, []string{"1"})},
		{Name: "day", Type: arrow.BinaryTypes.String, Nullable: true,
			Metadata: arrow.NewMetadata([]string{"PARQUET:field_id"}, []string{"2"})},
	}, nil)
}

// batchFile writes the incoming rows where the handle's table keeps its data,
// which is what the loader has done by the time the commit is reached.
func batchFile(t *testing.T, h *ice.Handle, rows [][2]string) string {
	t.Helper()
	sch := ledgerSchema()
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for _, r := range rows {
		b.Field(0).(*array.StringBuilder).Append(r[0])
		b.Field(1).(*array.StringBuilder).Append(r[1])
	}
	rec := b.NewRecord()
	defer rec.Release()

	dir := h.DataLocation()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "incoming.parquet")
	f, err := os.Create(path)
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
	// pqarrow's writer closes the file it was given.
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return path
}

func rowsIn(t *testing.T, h *ice.Handle) int64 {
	t.Helper()
	if err := h.Reload(context.Background()); err != nil {
		t.Fatal(err)
	}
	files, err := h.PlanDataFiles(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	var n int64
	for _, f := range files {
		n += f.RecordCount
	}
	return n
}

// run is one ingest run over the destination and its mirrors, cut short after
// `cut` catalogs have committed. cut < 0 means it runs to the end.
//
// The body is the loader's own sequence: ask this catalog whether the batch is
// already in its history, and append it if it is not.
func run(t *testing.T, keys []string, files []string, cut int, catalogs ...*ice.Handle) error {
	t.Helper()
	for i, h := range catalogs {
		if cut >= 0 && i == cut {
			return errCut
		}
		if err := h.Reload(context.Background()); err != nil {
			t.Fatal(err)
		}
		if applied(h, keys) {
			continue
		}
		if err := h.AppendFiles(context.Background(), files,
			map[string]string{ice.InputManifestProp: keys[0], ice.BatchKeyProp: keys[1]}); err != nil {
			t.Fatal(err)
		}
	}
	return nil
}

func applied(h *ice.Handle, keys []string) bool {
	for _, k := range keys {
		if h.BatchAlreadyApplied(k) {
			return true
		}
	}
	return false
}

// manifestKeys writes an extract manifest and returns the two keys the loader
// guards with: the digest of the manifest file, and the batch key derived from
// the window it describes.
func manifestKeys(t *testing.T, dir, name, startedAt, watermark string, rows int) []string {
	t.Helper()
	path := filepath.Join(dir, name)
	doc := map[string]any{
		// The version artio-extract stamps. Without it inmanifest.Load refuses
		// the document, which is the point of that check: a fixture that omits
		// it is not shaped like anything the extract writes.
		"manifest_version": "1",
		"tool":             "artio-extract",
		"tool_version":     "test",
		"mode":             "append",
		"table":            "raw.ledger",
		"output": map[string]any{
			"path": filepath.Join(dir, "extract-"+startedAt+".parquet"),
			"rows": rows,
		},
		"schema": map[string]any{
			"fields":      []any{map[string]any{"name": "id", "type": "string", "nullable": true}},
			"fingerprint": "sha256:fp",
		},
		"watermark":    map[string]any{"column": "day", "value": watermark},
		"chain":        map[string]any{"prev_manifest_sha256": "sha256:prev"},
		"started_at":   startedAt,
		"completed_at": startedAt,
	}
	b, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
	fileKey, err := hashFile(path)
	if err != nil {
		t.Fatal(err)
	}
	m, err := inmanifest.Load(path)
	if err != nil {
		t.Fatal(err)
	}
	return []string{fileKey, m.BatchKey()}
}

// A cut between two catalogs of a fan-out leaves the ones behind it without
// the batch, and the rerun has to fill exactly those in.
func TestRerunConvergesAfterEveryCut(t *testing.T) {
	for cut := 0; cut <= 3; cut++ {
		t.Run(fmt.Sprintf("cut_after_%d_of_3", cut), func(t *testing.T) {
			dest, m1, m2 := lake(t, "dest"), lake(t, "mirror1"), lake(t, "mirror2")
			files := []string{
				batchFile(t, dest, [][2]string{{"a", "d1"}, {"b", "d1"}}),
				// Each catalog holds its own copy of the shards; the loader
				// commits the one at its own mirror.
			}
			f1 := []string{batchFile(t, m1, [][2]string{{"a", "d1"}, {"b", "d1"}})}
			f2 := []string{batchFile(t, m2, [][2]string{{"a", "d1"}, {"b", "d1"}})}

			keys := manifestKeys(t, t.TempDir(), "extract.manifest.json", "2026-09-08T01:00:00Z", "d1", 2)

			// The run dies after `cut` catalogs have committed.
			for i, h := range []*ice.Handle{dest, m1, m2} {
				fs := [][]string{files, f1, f2}[i]
				if i >= cut {
					break
				}
				if err := run(t, keys, fs, -1, h); err != nil {
					t.Fatal(err)
				}
			}
			for i, h := range []*ice.Handle{dest, m1, m2} {
				want := int64(0)
				if i < cut {
					want = 2
				}
				if got := rowsIn(t, h); got != want {
					t.Fatalf("after the cut, catalog %d holds %d rows, want %d", i, got, want)
				}
			}

			// The rerun, over the same manifest: it must fill in the catalogs
			// the cut missed and leave the ones it reached alone.
			for i, h := range []*ice.Handle{dest, m1, m2} {
				fs := [][]string{files, f1, f2}[i]
				if err := run(t, keys, fs, -1, h); err != nil {
					t.Fatal(err)
				}
			}
			for i, h := range []*ice.Handle{dest, m1, m2} {
				if got := rowsIn(t, h); got != 2 {
					t.Fatalf("after the rerun, catalog %d holds %d rows, want the batch exactly once (2)", i, got)
				}
			}
		})
	}
}

// The cut this state machine exists for: the load committed and the run died
// before anything recorded that it had. The operator reruns the contract, so
// the extract runs again — over the same window, because the failed run never
// moved the watermark — and produces a manifest that is the same batch with
// later timestamps in it.
//
// The digest of the manifest file cannot see that: two extractions of one
// window differ in started_at, so they hash differently, and a guard holding
// only that digest lets the batch in a second time. The rows double silently,
// which is the failure the guard was put there to prevent.
func TestRerunOfTheSameWindowDoesNotDoubleLoad(t *testing.T) {
	dest := lake(t, "dest")
	files := []string{batchFile(t, dest, [][2]string{{"a", "d1"}, {"b", "d1"}})}
	dir := t.TempDir()

	first := manifestKeys(t, dir, "run1.manifest.json", "2026-09-08T01:00:00Z", "d1", 2)
	if err := run(t, first, files, -1, dest); err != nil {
		t.Fatal(err)
	}
	if got := rowsIn(t, dest); got != 2 {
		t.Fatalf("first load put %d rows in, want 2", got)
	}

	// The rerun: the same window extracted again, an hour later.
	second := manifestKeys(t, dir, "run2.manifest.json", "2026-09-08T02:00:00Z", "d1", 2)
	if first[0] == second[0] {
		t.Fatal("the two manifests hash the same; this test is not exercising a rerun")
	}
	if err := run(t, second, files, -1, dest); err != nil {
		t.Fatal(err)
	}
	if got := rowsIn(t, dest); got != 2 {
		t.Fatalf("the rerun of one window left %d rows, want 2 — the batch went in twice", got)
	}
}

// The other direction: the guard must not swallow a genuinely new batch. The
// next window is a different batch however similar it looks.
func TestNextWindowIsNotMistakenForAReplay(t *testing.T) {
	dest := lake(t, "dest")
	dir := t.TempDir()

	d1 := []string{batchFile(t, dest, [][2]string{{"a", "d1"}, {"b", "d1"}})}
	if err := run(t, manifestKeys(t, dir, "d1.manifest.json", "2026-09-08T01:00:00Z", "d1", 2), d1, -1, dest); err != nil {
		t.Fatal(err)
	}

	// Day two: the same row count, the same predecessor in the chain, a
	// different window.
	sch := ledgerSchema()
	_ = sch
	d2path := filepath.Join(dest.DataLocation(), "incoming-d2.parquet")
	writeParquet(t, d2path, [][2]string{{"c", "d2"}, {"d", "d2"}})
	if err := run(t, manifestKeys(t, dir, "d2.manifest.json", "2026-09-08T02:00:00Z", "d2", 2), []string{d2path}, -1, dest); err != nil {
		t.Fatal(err)
	}
	if got := rowsIn(t, dest); got != 4 {
		t.Fatalf("after two windows the table holds %d rows, want 4 — the second was refused as a replay", got)
	}
}

func writeParquet(t *testing.T, path string, rows [][2]string) {
	t.Helper()
	sch := ledgerSchema()
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for _, r := range rows {
		b.Field(0).(*array.StringBuilder).Append(r[0])
		b.Field(1).(*array.StringBuilder).Append(r[1])
	}
	rec := b.NewRecord()
	defer rec.Release()
	f, err := os.Create(path)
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
	// pqarrow's writer closes the file it was given.
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
}
