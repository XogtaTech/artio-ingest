package fileextract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// The converter is what makes csv, jsonl and avro runnable at all. What matters
// is that the rows survive intact and that the column set is the same every
// time — the contract's fingerprint is computed over it, and a schema that
// shifts between runs reports drift on data that never changed.

func write(t *testing.T, name, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatalf("write %s: %v", name, err)
	}
	return path
}

func readBack(t *testing.T, path string) ([]string, []map[string]string) {
	t.Helper()
	pf, err := file.NewParquetReader(mustOpen(t, path))
	if err != nil {
		t.Fatalf("open parquet: %v", err)
	}
	defer pf.Close()
	fr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.NewGoAllocator())
	if err != nil {
		t.Fatalf("reader: %v", err)
	}
	tbl, err := fr.ReadTable(t.Context())
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	defer tbl.Release()

	cols := make([]string, tbl.NumCols())
	for i := range cols {
		cols[i] = tbl.Schema().Field(i).Name
	}
	rows := make([]map[string]string, tbl.NumRows())
	for i := range rows {
		rows[i] = map[string]string{}
	}
	for c := 0; c < int(tbl.NumCols()); c++ {
		r := 0
		for _, chunk := range tbl.Column(c).Data().Chunks() {
			for i := 0; i < chunk.Len(); i++ {
				if !chunk.IsNull(i) {
					rows[r][cols[c]] = chunk.ValueStr(i)
				}
				r++
			}
		}
	}
	return cols, rows
}

func mustOpen(t *testing.T, path string) *os.File {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

func TestCSVRoundTrip(t *testing.T) {
	src := write(t, "p.csv", "id,name,email\n1,ANA,a@x.org\n2,BEN,b@x.org\n")
	dst := filepath.Join(t.TempDir(), "out.parquet")

	res, err := Convert(src, dst, CSV, nil)
	if err != nil {
		t.Fatalf("convert: %v", err)
	}
	if res.Rows != 2 {
		t.Fatalf("rows = %d, want 2", res.Rows)
	}
	cols, rows := readBack(t, dst)
	if strings.Join(cols, ",") != "id,name,email" {
		t.Fatalf("columns = %v", cols)
	}
	if rows[0]["name"] != "ANA" || rows[1]["email"] != "b@x.org" {
		t.Fatalf("values did not survive: %v", rows)
	}
}

func TestCSVKeepsHeaderOrder(t *testing.T) {
	// Column order is part of the schema the contract records. Sorting it here
	// would make the fingerprint disagree with the file for no reason.
	src := write(t, "p.csv", "zeta,alpha,mid\n1,2,3\n")
	dst := filepath.Join(t.TempDir(), "out.parquet")
	if _, err := Convert(src, dst, CSV, nil); err != nil {
		t.Fatalf("convert: %v", err)
	}
	cols, _ := readBack(t, dst)
	if strings.Join(cols, ",") != "zeta,alpha,mid" {
		t.Fatalf("header order lost: %v", cols)
	}
}

func TestCSVShortRowBecomesNullNotEmpty(t *testing.T) {
	// A missing field and an empty field are different facts, and only one of
	// them means the value was absent.
	src := write(t, "p.csv", "a,b,c\n1,2\n")
	dst := filepath.Join(t.TempDir(), "out.parquet")
	if _, err := Convert(src, dst, CSV, nil); err != nil {
		t.Fatalf("convert: %v", err)
	}
	_, rows := readBack(t, dst)
	if _, present := rows[0]["c"]; present {
		t.Fatalf("short row filled c instead of leaving it null: %v", rows[0])
	}
}

func TestJSONLTakesColumnsFromTheWholeFile(t *testing.T) {
	// The second object introduces a key the first does not have. Reading the
	// column set from line one would drop it silently.
	src := write(t, "p.jsonl", `{"id":1,"name":"ANA"}
{"id":2,"name":"BEN","email":"b@x.org"}
`)
	dst := filepath.Join(t.TempDir(), "out.parquet")
	if _, err := Convert(src, dst, JSONL, nil); err != nil {
		t.Fatalf("convert: %v", err)
	}
	cols, rows := readBack(t, dst)
	if strings.Join(cols, ",") != "email,id,name" {
		t.Fatalf("columns = %v, want the union, sorted", cols)
	}
	if rows[1]["email"] != "b@x.org" {
		t.Fatalf("late key lost: %v", rows[1])
	}
	if _, present := rows[0]["email"]; present {
		t.Fatalf("absent key was filled in: %v", rows[0])
	}
}

func TestJSONLNumbersDoNotBecomeScientific(t *testing.T) {
	// encoding/json decodes every number as float64, and %v on 1000000 gives
	// 1e+06 — which is not what the file said and not what anyone joins on.
	src := write(t, "p.jsonl", `{"id":1000000,"amt":12.5}`+"\n")
	dst := filepath.Join(t.TempDir(), "out.parquet")
	if _, err := Convert(src, dst, JSONL, nil); err != nil {
		t.Fatalf("convert: %v", err)
	}
	_, rows := readBack(t, dst)
	if rows[0]["id"] != "1000000" {
		t.Fatalf("id = %q, want 1000000", rows[0]["id"])
	}
	if rows[0]["amt"] != "12.5" {
		t.Fatalf("amt = %q, want 12.5", rows[0]["amt"])
	}
}

func TestJSONLColumnsAreStableAcrossRuns(t *testing.T) {
	// Map iteration order would otherwise change the schema between runs, and
	// the contract's fingerprint would report drift on an unchanged file.
	src := write(t, "p.jsonl", `{"c":1,"a":2,"b":3}`+"\n")
	var first []string
	for i := 0; i < 10; i++ {
		dst := filepath.Join(t.TempDir(), "out.parquet")
		if _, err := Convert(src, dst, JSONL, nil); err != nil {
			t.Fatalf("convert: %v", err)
		}
		cols, _ := readBack(t, dst)
		if first == nil {
			first = cols
			continue
		}
		if strings.Join(cols, ",") != strings.Join(first, ",") {
			t.Fatalf("columns vary between runs: %v then %v", first, cols)
		}
	}
}

func TestDetectByExtensionAndContent(t *testing.T) {
	if got, _ := Detect("x.csv", ""); got != CSV {
		t.Errorf("csv extension = %v", got)
	}
	if got, _ := Detect("x.ndjson", ""); got != JSONL {
		t.Errorf("ndjson extension = %v", got)
	}
	// An override wins, because a .dat file can be anything and the operator
	// knows which.
	if got, _ := Detect("x.dat", "jsonl"); got != JSONL {
		t.Errorf("override = %v", got)
	}
	// Content sniff for an extension that says nothing.
	src := write(t, "mystery.dat", `{"a":1}`+"\n")
	if got, err := Detect(src, ""); err != nil || got != JSONL {
		t.Errorf("sniff = %v (%v)", got, err)
	}
}

func TestUnknownFileIsRefusedWithAdvice(t *testing.T) {
	src := write(t, "mystery.dat", "not json, not avro\n")
	_, err := Detect(src, "")
	if err == nil {
		t.Fatal("an unidentifiable file was accepted")
	}
	if !strings.Contains(err.Error(), "-format") {
		t.Fatalf("error does not say how to resolve it: %v", err)
	}
}

// Parquet is no longer refused — it is copied rather than rewritten, which is
// what a push needs. See passthrough_test.go. A missing source is still an
// error, and should say which file it could not find.
func TestParquetPassthroughReportsAMissingSource(t *testing.T) {
	_, err := Convert("x.parquet", "out.parquet", Parquet, nil)
	if err == nil {
		t.Fatal("a source that does not exist was accepted")
	}
	if !strings.Contains(err.Error(), "x.parquet") {
		t.Fatalf("error does not name the file: %v", err)
	}
}
