package main

import (
	"os"
	"path/filepath"
	"testing"
)

// samePlace decides whether a file has to move. Getting it wrong in the
// permissive direction copies a file onto itself, and a copy that opens the
// destination for writing truncates the source first — so this is a
// correctness check, not an optimisation.
func TestSamePlace(t *testing.T) {
	dir := t.TempDir()
	local := filepath.Join(dir, "batch.parquet")

	cases := []struct {
		name     string
		src, dst string
		want     bool
	}{
		{"identical paths", local, local, true},
		{"file scheme on the destination", local, "file://" + local, true},
		{"file scheme on both", "file://" + local, "file://" + local, true},
		{"different names in one directory", local, filepath.Join(dir, "other.parquet"), false},
		{"local source, object destination", local, "s3://warehouse/landed/batch.parquet", false},
		{"gcs destination", local, "gs://bucket/landed/batch.parquet", false},
		{"azure destination", local, "abfss://c@a.dfs.core.windows.net/b.parquet", false},
		// @table can resolve the destination to the very prefix the batch was
		// landed on. Copying an object onto itself through the FileIO rewrites
		// it at best, so the file is referenced where it already is.
		{"the same object", "s3://warehouse/db/tbl/data/b.parquet", "s3://warehouse/db/tbl/data/b.parquet", true},
		{"another cloud entirely", "s3://landing/customer/b.parquet", "abfss://c@a.dfs.core.windows.net/tbl/data/b.parquet", false},
		{"the same bucket, a different key", "s3://landing/customer/b.parquet", "s3://landing/tbl/data/b.parquet", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := samePlace(tc.src, tc.dst); got != tc.want {
				t.Errorf("samePlace(%q, %q) = %v, want %v", tc.src, tc.dst, got, tc.want)
			}
		})
	}
}

// A file that is not on this machine was landed by something else and has
// nothing to push.
func TestReadableLocally(t *testing.T) {
	dir := t.TempDir()
	here := filepath.Join(dir, "here.parquet")
	if err := os.WriteFile(here, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	got := readableLocally([]string{
		here,
		"file://" + here,
		filepath.Join(dir, "absent.parquet"),
		"s3://warehouse/landed/elsewhere.parquet",
	})
	if len(got) != 2 {
		t.Fatalf("readableLocally returned %v, want the two that exist", got)
	}
}
