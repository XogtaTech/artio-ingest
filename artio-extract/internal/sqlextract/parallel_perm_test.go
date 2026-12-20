package sqlextract

import (
	"database/sql"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// Every part file is written 0600; the directory ExtractParallel makes for
// them used to be 0755, which let every other user list the parts.
func TestExtractParallelOutputDirectoryIsNotWorldReadable(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX permission bits")
	}
	root := t.TempDir()
	db, err := sql.Open("sqlite", filepath.Join(root, "p.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`CREATE TABLE t (id INTEGER); INSERT INTO t VALUES (1), (2), (3), (4)`); err != nil {
		t.Fatal(err)
	}
	outDir := filepath.Join(root, "out", "parts")
	if _, _, _, err := ExtractParallel(db, "SELECT id FROM t", "id", outDir, 2, 100, "", nil); err != nil {
		t.Fatal(err)
	}
	fi, err := os.Stat(outDir)
	if err != nil {
		t.Fatal(err)
	}
	if perm := fi.Mode().Perm(); perm&0o007 != 0 {
		t.Fatalf("output directory mode %o grants other users access; want none", perm)
	}
}
