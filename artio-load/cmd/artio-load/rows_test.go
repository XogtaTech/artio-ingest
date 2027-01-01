package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
)

// restate changes the row count that a batch's manifest states.
func restate(t *testing.T, manifest string, rows int) {
	t.Helper()
	b, err := os.ReadFile(manifest)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	m["output"].(map[string]any)["rows"] = rows
	if b, err = json.Marshal(m); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(manifest, b, 0o600); err != nil {
		t.Fatal(err)
	}
}

// A batch whose files do not hold the rows its manifest states is refused
// before anything is committed, in every load mode and wherever the files
// are; one whose files do is loaded.
func TestVerifyRowsHoldsTheManifestToItsFiles(t *testing.T) {
	for _, mode := range []string{"append", "append in place", "snapshot", "upsert"} {
		t.Run(mode, func(t *testing.T) {
			dir := t.TempDir()
			catalogURI := "file:" + filepath.Join(dir, "catalog.db")
			props := "sql.driver=sqlite,sql.dialect=sqlite,warehouse=file://" + filepath.Join(dir, "warehouse")
			prefix := "@table"
			src := filepath.Join(dir, "in", "day.parquet")
			if mode == "append in place" {
				prefix = "file://" + filepath.Join(dir, "in")
			}
			m := extractFile(t, src, []int64{1, 2, 3}, []string{"aa", "bb", "cc"})
			load := func() int {
				args := []string{"-catalog-provider", "sql", "-catalog-uri", catalogURI, "-catalog-props", props,
					"-table", "raw.people", "-input-manifest", m, "-create-if-absent", "-verify-rows", "-object-prefix", prefix}
				switch mode {
				case "snapshot":
					return runSnapshot(append(args, "-partition-column", "day", "-partition-value", "2026-12-18"))
				case "upsert":
					return runUpsert(append(args, "-key", "id"))
				}
				return runAppend(args)
			}
			rows := func() int64 {
				h, err := ice.Open(context.Background(), "sql", catalogURI, "raw.people", parseProps(props))
				if err != nil {
					t.Fatal(err)
				}
				tbl, err := h.Tbl.Scan().ToArrowTable(context.Background())
				if err != nil {
					t.Fatal(err)
				}
				defer tbl.Release()
				return tbl.NumRows()
			}

			restate(t, m, 1000)
			if rc := load(); rc == 0 {
				t.Fatal("a manifest that states 1000 rows was accepted for a file of 3")
			}
			if n := rows(); n != 0 {
				t.Fatalf("the refused batch left %d rows in the table", n)
			}
			restate(t, m, 3)
			if rc := load(); rc != 0 {
				t.Fatalf("the honest manifest was refused: exit %d", rc)
			}
			if n := rows(); n != 3 {
				t.Fatalf("table holds %d rows, want 3", n)
			}
		})
	}
}

func TestCheckRowsSaysBothCounts(t *testing.T) {
	m := extractFile(t, filepath.Join(t.TempDir(), "f.parquet"), []int64{1, 2}, []string{"a", "b"})
	path := strings.TrimSuffix(m, ".manifest.json")
	open := sourceRows(context.Background(), nil)
	if err := checkRows(4, []rowFile{{path, open}, {path, open}}); err != nil {
		t.Errorf("two files of two rows: %v", err)
	}
	err := checkRows(5, []rowFile{{path, open}})
	if err == nil || !strings.Contains(err.Error(), "states 5 rows and the files hold 2") {
		t.Errorf("err = %v", err)
	}
	if err := checkRows(0, []rowFile{{path + ".absent", open}}); err == nil {
		t.Error("a file that cannot be read was counted as empty")
	}
}
