package fileextract

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

// A Parquet source used to be refused outright, on the reasoning that it was
// already somewhere the table could read it. That only holds when the platform
// runs beside the warehouse. Pushing from where the data is means an existing
// Parquet file still has to move — copied, never rewritten, because rewriting
// would discard the source's own types and row-group layout for nothing.

func TestParquetIsCopiedNotRewritten(t *testing.T) {
	dir := t.TempDir()
	src := write(t, "in.csv", "id,name\n1,Ada\n2,Alan\n3,Grace\n")

	// Make a Parquet fixture with the package's own converter.
	first := filepath.Join(dir, "first.parquet")
	made, err := Convert(src, first, CSV, nil)
	if err != nil {
		t.Fatal(err)
	}
	if made.Rows != 3 {
		t.Fatalf("fixture has %d rows, want 3", made.Rows)
	}

	dst := filepath.Join(dir, "pushed.parquet")
	got, err := Convert(first, dst, Parquet, nil)
	if err != nil {
		t.Fatalf("Parquet passthrough refused: %v", err)
	}
	if got.Rows != made.Rows {
		t.Errorf("rows = %d, want %d", got.Rows, made.Rows)
	}
	if len(got.Columns) != len(made.Columns) {
		t.Fatalf("columns = %v, want %v", got.Columns, made.Columns)
	}
	for i := range got.Columns {
		if got.Columns[i] != made.Columns[i] {
			t.Errorf("column %d = %q, want %q", i, got.Columns[i], made.Columns[i])
		}
	}

	before, err := os.ReadFile(first)
	if err != nil {
		t.Fatal(err)
	}
	after, err := os.ReadFile(dst)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(before, after) {
		t.Errorf("the file was rewritten, not copied: %d bytes in, %d out",
			len(before), len(after))
	}
}

func TestParquetPassthroughInPlaceIsNotDestructive(t *testing.T) {
	dir := t.TempDir()
	src := write(t, "in.csv", "id\n1\n2\n")
	pq := filepath.Join(dir, "same.parquet")
	if _, err := Convert(src, pq, CSV, nil); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(pq)
	if err != nil {
		t.Fatal(err)
	}

	// Source and destination resolve to the same file: it is already where it
	// needs to be. Copying a file onto itself truncates it first.
	got, err := Convert(pq, pq, Parquet, nil)
	if err != nil {
		t.Fatal(err)
	}
	if got.Rows != 2 {
		t.Errorf("rows = %d, want 2", got.Rows)
	}
	after, err := os.ReadFile(pq)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(before, after) {
		t.Fatal("the file was destroyed by being copied onto itself")
	}
}
