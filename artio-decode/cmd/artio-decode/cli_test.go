package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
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
	bin := filepath.Join(t.TempDir(), "artio-decode")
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
	cmd := exec.Command(bin, "-copybook", filepath.Join(td, "pscale.cpy"), "-data", "s3://bucket/pscale.dat",
		"-out", filepath.Join(t.TempDir(), "x.parquet"), "-O", "record_length=9")
	b, err := cmd.CombinedOutput()
	if err == nil || !strings.Contains(string(b), "not linked") {
		t.Fatalf("err = %v, output %s; want the refusal", err, b)
	}
}
