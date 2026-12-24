package main

import (
	"flag"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runner"
)

// A run whose rows committed and whose evidence did not exits 3, not 1, and
// its message tells whoever reads it not to send the rows again and how to
// finish the evidence alone.
func TestACommittedRunExitsThreeAndSaysDoNotResend(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stderr
	os.Stderr = w
	code := reportCommitted(runner.RunState{
		RunID: "01a2-run", RunDir: "/state/c/runs/20261220T000000Z",
		Data: runner.DataCommitted, Checkpoint: runner.CheckpointPublished,
		Evidence: runner.EvidenceFailed, EvidenceError: "mkdir /evidence: read-only file system",
		RowsMustNotBeResent: true,
	}, "contracts/c.yaml")
	w.Close()
	os.Stderr = saved
	out, _ := io.ReadAll(r)

	if code != 3 {
		t.Errorf("exit %d, want 3", code)
	}
	for _, want := range []string{
		"DO NOT RESEND",
		"data: committed, checkpoint: published, evidence: failed",
		"artio-run evidence retry /state/c/runs/20261220T000000Z -contract contracts/c.yaml",
	} {
		if !strings.Contains(string(out), want) {
			t.Errorf("message lacks %q:\n%s", want, out)
		}
	}
}

func stderrOf(t *testing.T, f func() int) (int, string) {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stderr
	os.Stderr = w
	code := f()
	w.Close()
	os.Stderr = saved
	out, _ := io.ReadAll(r)
	return code, string(out)
}

// -catalogs-file after the contract path is the one read. run parsed it and
// had already taken the value from before the path.
func TestCatalogsFileAfterThePathIsRead(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "c.yaml")
	if err := os.WriteFile(path, []byte(`contract: 1
name: c
source: {kind: sql, engine: sqlite, dsn_ref: "file:/run/dsn", table: orders}
schema: {fields: [{name: id, type: integer}]}
destination:
  format: iceberg
  catalog: lake
  table: raw.orders
  load: {mode: append}
`), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CATALOGS_FILE", "")
	missing := filepath.Join(dir, "named-after-the-path.json")
	for name, f := range map[string]func() int{
		"run":      func() int { return runRun([]string{path, "-state", dir, "-catalogs-file", missing}) },
		"validate": func() int { return runValidate([]string{path, "-catalogs-file", missing}) },
		"archive":  func() int { return cmdArchive([]string{path, "-to", dir, "-catalogs-file", missing}) },
	} {
		if code, out := stderrOf(t, f); code == 0 || !strings.Contains(out, filepath.Base(missing)) {
			t.Errorf("%s: exit %d, and it did not look in the file it was given: %s", name, code, out)
		}
	}
}

func TestParseArgs(t *testing.T) {
	for _, c := range []struct {
		args string
		want int
		got  []string
		bad  bool
	}{
		{"c.yaml -b -s x", 1, []string{"c.yaml"}, false},
		{"-b c.yaml -s x", 1, []string{"c.yaml"}, false},
		{"-b -s x c.yaml", 1, []string{"c.yaml"}, false},
		{"-b -s x", 0, nil, false},
		{"c.yaml d.yaml -b -s x", 1, nil, true},
		{"-b false -s x c.yaml", 1, nil, true}, // a bool takes =false
		{"stray -b -s x", 0, nil, true},
	} {
		fs := flag.NewFlagSet("run", flag.ContinueOnError)
		b, s := fs.Bool("b", false, ""), fs.String("s", "", "")
		var got []string
		var err error
		_, _ = stderrOf(t, func() int { got, err = parseArgs(fs, strings.Fields(c.args), c.want); return 0 })
		if (err != nil) != c.bad || !c.bad && (!reflect.DeepEqual(got, c.got) || !*b || *s != "x") {
			t.Errorf("%s: %q, err %v, -b %v, -s %q", c.args, got, err, *b, *s)
		}
	}
}
