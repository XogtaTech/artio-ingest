package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// buildCLI builds this command once per test binary.
func buildCLI(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "artio-decode"+exeSuffix)
	if out, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, out)
	}
	return bin
}

// The pscale fixture (PIC 9(2)PPP and PIC PPP9(2)) used to panic inside
// arrow-go: leading P gave decimal(2,5), a scale past its precision. Both
// paths (the default column path and the record path) now write the values
// exactly.
func TestPScaleFixtureWritesParquet(t *testing.T) {
	bin := buildCLI(t)
	td := filepath.Join("..", "..", "testdata")
	for _, fast := range []string{"true", "false"} {
		out := filepath.Join(t.TempDir(), "ps.parquet")
		// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the artio-decode binary buildCLI compiled into t.TempDir() on the testdata pscale fixture, argv form, no shell
		cmd := exec.Command(bin, "-copybook", filepath.Join(td, "pscale.cpy"), "-data", filepath.Join(td, "pscale.dat"),
			"-out", out, "-O", "record_length=9", "-O", "fast_path="+fast)
		if b, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("fast_path=%s: %v\n%s", fast, err, b)
		}
		raw, err := os.ReadFile(out)
		if err != nil {
			t.Fatal(err)
		}
		rdr, err := file.NewParquetReader(bytes.NewReader(raw))
		if err != nil {
			t.Fatal(err)
		}
		fr, err := pqarrow.NewFileReader(rdr, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
		if err != nil {
			t.Fatal(err)
		}
		tbl, err := fr.ReadTable(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		got := map[string][]string{}
		for i := 0; i < int(tbl.NumCols()); i++ {
			col := tbl.Column(i)
			for _, ch := range col.Data().Chunks() {
				for r := 0; r < ch.Len(); r++ {
					var s string
					switch a := ch.(type) {
					case *array.Decimal128:
						s = a.Value(r).ToString(a.DataType().(*arrow.Decimal128Type).Scale)
					default:
						s = a.ValueStr(r)
					}
					got[col.Name()] = append(got[col.Name()], s)
				}
			}
		}
		tbl.Release()
		// From pscale.expected.json, the fixture's independent oracle.
		want := map[string][]string{
			"ps_up":   {"42000", "7000"},
			"ps_down": {"0.00042", "0.00003"},
			"ps_norm": {"123.45", "0.99"},
		}
		for k, v := range want {
			if strings.Join(got[k], ",") != strings.Join(v, ",") {
				t.Errorf("fast_path=%s %s = %v, want %v", fast, k, got[k], v)
			}
		}
	}
}

// artio-decode reads and writes local files and stdio. It does not link
// mainframeconv's remote storage backends, so a bucket URL is refused, naming
// what is missing, rather than attempted.
func TestRemoteReferenceIsRefused(t *testing.T) {
	bin := buildCLI(t)
	td := filepath.Join("..", "..", "testdata")
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the buildCLI binary with a literal s3:// -data to check it is refused, argv form, no shell
	cmd := exec.Command(bin, "-copybook", filepath.Join(td, "pscale.cpy"), "-data", "s3://bucket/pscale.dat",
		"-out", filepath.Join(t.TempDir(), "x.parquet"), "-O", "record_length=9")
	b, err := cmd.CombinedOutput()
	if err == nil || !strings.Contains(string(b), "not linked") {
		t.Fatalf("err = %v, output %s; want the refusal", err, b)
	}
}

// -O strict_sign_overpunch=true is honoured by every output format this
// command writes, with one error: it used to reach only the canon-backed text
// formats, while Parquet and Avro decoded the overpunch leniently.
func TestStrictOverpunchEveryFormat(t *testing.T) {
	bin := buildCLI(t)
	dir := t.TempDir()
	cpy := filepath.Join(dir, "s.cpy")
	dat := filepath.Join(dir, "s.dat")
	if err := os.WriteFile(cpy, []byte("       01  R.\n           05  ID  PIC 9(2).\n           05  U   PIC 9(3).\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	// Record 2's unsigned U ends in a positive overpunch (zone C).
	if err := os.WriteFile(dat, []byte{0xF0, 0xF1, 0xF1, 0xF2, 0xF3, 0xF0, 0xF2, 0xF1, 0xF2, 0xC3}, 0o600); err != nil {
		t.Fatal(err)
	}
	const want = `writing record 2: canon: field "U" (offset 2, 3 bytes): decode: unexpected sign overpunch (zone 0xC) on unsigned field`
	for _, format := range []string{"parquet", "avro", "csv", "jsonl"} {
		for _, fast := range []string{"true", "false"} {
			for _, strict := range []string{"false", "true"} {
				// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the buildCLI binary on a copybook and data file this test wrote to t.TempDir(), argv form, no shell
				cmd := exec.Command(bin, "-copybook", cpy, "-data", dat, "-out", filepath.Join(dir, "o."+format),
					"-O", "output_format="+format, "-O", "fast_path="+fast, "-O", "strict_sign_overpunch="+strict)
				b, err := cmd.CombinedOutput()
				if strict == "false" {
					if err != nil {
						t.Errorf("%s fast=%s lenient: %v\n%s", format, fast, err, b)
					}
					continue
				}
				if err == nil || !strings.Contains(string(b), want) {
					t.Errorf("%s fast=%s strict: err=%v\n%s\nwant %s", format, fast, err, b, want)
				}
			}
		}
	}
}

// exeSuffix is what go build gives an executable on this OS; Windows runs
// nothing without it.
var exeSuffix = func() string {
	if runtime.GOOS == "windows" {
		return ".exe"
	}
	return ""
}()

// Go's flag package drops every flag after an argument that is not one.
func TestAStrayArgumentIsRefusedByName(t *testing.T) {
	bin := buildCLI(t)
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the binary buildCLI compiled into t.TempDir(), argv form, no shell
	out, err := exec.Command(bin, "-copybook", "a.cpy", "stray", "-data", "b.dat").CombinedOutput()
	if err == nil || !strings.Contains(string(out), `unexpected argument "stray"`) {
		t.Errorf("err %v: %s", err, out)
	}
}
