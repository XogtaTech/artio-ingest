package main

import (
	"encoding/csv"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
)

// Everything an extraction writes is readable by its owner and nobody else.
//
// os.Create opens at 0666 before umask, which on an ordinary host lands at
// 0644, and these files are written wherever -out points rather than inside a
// private directory that would cover for the mode. So every dataset the
// platform extracted was readable by every local account — not through a bug in
// the pipeline but through the default of the function that made the file.
//
// The binary is run rather than the writer called, because the mode is a
// property of the artefact on disk and that is what an auditor looks at.
func TestAnExtractionWritesNothingOthersCanRead(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows has no mode bits: an output takes the ACL of the directory it is written to")
	}
	dir := t.TempDir()
	src := filepath.Join(dir, "src.csv")
	f, err := os.Create(src)
	if err != nil {
		t.Fatal(err)
	}
	w := csv.NewWriter(f)
	_ = w.Write([]string{"id", "email"})
	for i := 0; i < 20; i++ {
		_ = w.Write([]string{"1", "user@example.com"})
	}
	w.Flush()
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	bin := filepath.Join(dir, "artio-extract")
	if out, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	out := filepath.Join(dir, "out.parquet")
	manifest := filepath.Join(dir, "m.json")
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the artio-extract binary this test just built into t.TempDir(), argv form, no shell
	if o, err := exec.Command(bin, "files", "-data", src, "-out", out,
		"-manifest", manifest).CombinedOutput(); err != nil {
		t.Fatalf("extract: %v\n%s", err, o)
	}

	checked := 0
	for _, p := range []string{out, manifest} {
		fi, err := os.Stat(p)
		if err != nil {
			t.Fatalf("%s: %v", p, err)
		}
		checked++
		if m := fi.Mode().Perm(); m&0o077 != 0 {
			t.Errorf("%s is mode %04o — every account on this host can read it, and it holds "+
				"the extracted data", filepath.Base(p), m)
		}
	}
	if checked != 2 {
		t.Fatalf("checked %d files, want 2; the extraction produced less than it should have", checked)
	}
}
