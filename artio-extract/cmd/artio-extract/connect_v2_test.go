package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/apache/arrow-go/v18/arrow/array"
	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/connectv2"
	"github.com/xogtatech/artio-connect/connectv2/memory"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/fileextract"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// Two v2 connectors over the same table: memv2eq is artio-connect's
// reference connector, with every capability; memv2plain is the same table
// behind a connector that declares none — one split, no projection, no
// filter — so everything it does not do is left to the host.
func init() {
	full := memory.New("memv2eq", map[string]memory.Table{"T": v2Table(500)})
	connectv2.Register(full)
	connectv2.Register(plainV2("memv2plain", memory.New("memv2plain", map[string]memory.Table{"T": v2Table(500)})))
}

func plainV2(kind string, inner connectv2.Registration) connectv2.Registration {
	return connectv2.Registration{
		Kind: kind, Describe: "the reference connector with no capabilities declared",
		Plan: func(ctx context.Context, cfg connect.Config, req connectv2.ReadRequest) (connectv2.Plan, error) {
			cfg.Options = map[string]string{}
			p, err := inner.Plan(ctx, cfg, connectv2.ReadRequest{MaxSplits: 1})
			if err != nil {
				return p, err
			}
			p.Applied, p.Watermark = make([]bool, len(req.Filter)), ""
			return p, nil
		},
		Open: func(ctx context.Context, cfg connect.Config, req connectv2.OpenRequest) (connectv2.Source, error) {
			cfg.Options = map[string]string{}
			req.Read = connectv2.ReadRequest{MaxSplits: 1}
			return inner.Open(ctx, cfg, req)
		},
	}
}

func TestParseContract(t *testing.T) {
	for in, want := range map[string]int{"": 1, "v1": 1, "1": 1, "V2": 2, "v2": 2, "2": 2} {
		if got, err := parseContract(in); err != nil || got != want {
			t.Errorf("parseContract(%q) = %d, %v; want %d", in, got, err, want)
		}
	}
	if _, err := parseContract("v3"); err == nil {
		t.Error("v3 was accepted")
	}
}

// readAll drains a v2 read as the extract stages would, copying each row.
func readAll(t *testing.T, r *v2Rows) [][]any {
	t.Helper()
	var out [][]any
	for {
		values, present, err := r.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		row := make([]any, len(values))
		for i := range values {
			if present[i] {
				row[i] = values[i]
			}
		}
		out = append(out, row)
	}
	if err := r.Close(); err != nil {
		t.Fatal(err)
	}
	return out
}

// expected is the table's rows that satisfy every filter, as v1 text,
// with the dropped columns NULL: what the host must produce whatever the
// connector pushed down.
func expected(t *testing.T, filter []connectv2.Expr, drop map[string]bool) [][]any {
	t.Helper()
	tab := v2Table(500)
	var out [][]any
	for _, r := range tab.Rows {
		keep := true
		for _, f := range filter {
			keep = keep && connectv2.Eval(f, tab.Schema, r)
		}
		if !keep {
			continue
		}
		row := make([]any, len(r))
		for i, v := range r {
			if v.IsNull() || drop[tab.Schema.Columns[i].Name] {
				continue
			}
			s, err := connectv2.FormatText(v, tab.Schema.Columns[i].Type)
			if err != nil {
				t.Fatal(err)
			}
			row[i] = s
		}
		out = append(out, row)
	}
	return out
}

// The host sends what the connector declares it can take and keeps the rest:
// with every capability the projection and the plain comparisons go to the
// connector and only the OR (which the reference connector reports
// unapplied) stays here; with none, the host projects and filters it all.
// The rows are the same either way.
func TestV2NegotiatesCapabilitiesAndKeepsTheResidual(t *testing.T) {
	since := "1400"
	or := connectv2.Or(connectv2.Lt("ID", connectv2.Int64Value(50)), connectv2.Gt("ID", connectv2.Int64Value(450)))
	drop := []string{"CARD", "SEEN"}
	want := expected(t, []connectv2.Expr{or, connectv2.Gt("VERSION", connectv2.Int64Value(1400))},
		map[string]bool{"CARD": true, "SEEN": true})
	if len(want) == 0 || len(want) == 500 {
		t.Fatalf("a filter that selects %d rows tests nothing", len(want))
	}
	for _, tc := range []struct {
		kind         string
		options      map[string]string
		wantPushed   int
		wantResidual int
		wantSplits   int
	}{
		{"memv2eq", map[string]string{"splits": "4", "watermark": "VERSION"}, 1, 1, 4},
		{"memv2plain", map[string]string{}, 0, 2, 1},
	} {
		reg, err := connectv2.Lookup(tc.kind)
		if err != nil {
			t.Fatal(err)
		}
		cfg := connect.Config{Kind: tc.kind, Location: "T", Options: tc.options}
		r, err := openV2(context.Background(), reg, cfg, v2Request{Drop: drop, WatermarkColumn: "VERSION",
			Since: &since, Filter: []connectv2.Expr{or}, Readers: 3})
		if err != nil {
			t.Fatalf("%s: %v", tc.kind, err)
		}
		n := r.Negotiated
		if !reflect.DeepEqual(n.Columns, []string{"ID", "NAME", "AMOUNT", "BORN", "VERSION"}) {
			t.Errorf("%s: projection sent %q", tc.kind, n.Columns)
		}
		if len(n.Pushed) != tc.wantPushed || len(n.Residual) != tc.wantResidual || n.Splits != tc.wantSplits {
			t.Errorf("%s: negotiated %s", tc.kind, n)
		}
		if tc.kind == "memv2eq" && (n.Pushed[0] != "VERSION > int64 1400" || n.Watermark != "VERSION" || n.Readers != 3) {
			t.Errorf("%s: negotiated %s, plan watermark %q", tc.kind, n, n.Watermark)
		}
		if got := r.Columns(); !reflect.DeepEqual(got, []string{"ID", "NAME", "CARD", "AMOUNT", "BORN", "SEEN", "VERSION"}) {
			t.Errorf("%s: landed columns %q", tc.kind, got)
		}
		got := readAll(t, r)
		if !reflect.DeepEqual(got, want) {
			t.Errorf("%s: %d rows, want %d; first %v want %v", tc.kind, len(got), len(want), first(got), first(want))
		}
		wm, err := r.watermark()
		if err != nil || wm == nil || wm.Column != "VERSION" || wm.Value != "1998" {
			t.Errorf("%s: watermark %+v %v", tc.kind, wm, err)
		}
	}
}

func first(rows [][]any) []any {
	if len(rows) == 0 {
		return nil
	}
	return rows[0]
}

// A read past every row records the bound it was given, so the next run
// continues from the same place; a NULL watermark fails the read.
func TestV2WatermarkEdges(t *testing.T) {
	reg, _ := connectv2.Lookup("memv2eq")
	cfg := connect.Config{Kind: "memv2eq", Location: "T", Options: map[string]string{"splits": "3"}}
	since := "1998"
	r, err := openV2(context.Background(), reg, cfg, v2Request{WatermarkColumn: "VERSION", Since: &since, Readers: 2})
	if err != nil {
		t.Fatal(err)
	}
	if rows := readAll(t, r); len(rows) != 0 {
		t.Fatalf("%d rows past the last version", len(rows))
	}
	if wm, _ := r.watermark(); wm == nil || wm.Value != "1998" {
		t.Fatalf("watermark after an empty window: %+v", wm)
	}
	r, err = openV2(context.Background(), reg, cfg, v2Request{WatermarkColumn: "NAME", Readers: 2})
	if err != nil {
		t.Fatal(err)
	}
	for {
		_, _, err = r.Next()
		if err != nil {
			break
		}
	}
	_ = r.Close()
	if err == io.EOF || !strings.Contains(err.Error(), "NULL") {
		t.Fatalf("a NULL watermark: %v", err)
	}
	bad := "not-a-number"
	if _, err := openV2(context.Background(), reg, cfg, v2Request{WatermarkColumn: "VERSION", Since: &bad}); err == nil {
		t.Fatal("a lower bound that is not the column's type was accepted")
	}
}

// Rows read ahead are not handed over once the read is cancelled: the next
// call fails, and keeps failing, and Close stops every split. (artio-connect's
// ToV1 adapter can return rows it buffered after a cancellation; this host
// does not go through it.)
func TestV2CancelledReadHandsNothingMore(t *testing.T) {
	reg, _ := connectv2.Lookup("memv2eq")
	cfg := connect.Config{Kind: "memv2eq", Location: "T", Options: map[string]string{"splits": "4"}}
	ctx, cancel := context.WithCancel(context.Background())
	r, err := openV2(ctx, reg, cfg, v2Request{Readers: 4})
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := r.Next(); err != nil {
		t.Fatal(err)
	}
	cancel()
	for i := 0; i < 3; i++ {
		if _, _, err := r.Next(); !errors.Is(err, context.Canceled) {
			t.Fatalf("Next after cancel: %v", err)
		}
	}
	if err := r.Close(); err != nil {
		t.Fatal(err)
	}
	if _, _, err := r.Next(); err == nil || err == io.EOF {
		t.Fatalf("Next after Close: %v", err)
	}
}

// runQuiet runs runConnect with its stdout and stderr captured.
func runQuiet(t *testing.T, args ...string) (stdout, stderr string, rc int) {
	t.Helper()
	or, ow, _ := os.Pipe()
	er, ew, _ := os.Pipe()
	oldOut, oldErr := os.Stdout, os.Stderr
	os.Stdout, os.Stderr = ow, ew
	var wg sync.WaitGroup
	var ob, eb []byte
	wg.Add(2)
	go func() { defer wg.Done(); ob, _ = io.ReadAll(or) }()
	go func() { defer wg.Done(); eb, _ = io.ReadAll(er) }()
	rc = runConnect(args)
	ow.Close()
	ew.Close()
	os.Stdout, os.Stderr = oldOut, oldErr
	wg.Wait()
	return string(ob), string(eb), rc
}

func loadManifest(t *testing.T, path string) *manifest.Manifest {
	t.Helper()
	m, err := manifest.Load(path)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// landed is what a run put on disk that the next system reads: the shards'
// digest and size, the row count, and the schema.
type landed struct {
	SHA256      string
	Bytes       int64
	Rows        int
	Fields      []manifest.Field
	Fingerprint string
}

func landedBy(t *testing.T, version, kind string, args ...string) (landed, *manifest.Manifest, string) {
	t.Helper()
	out := filepath.Join(t.TempDir(), "t.parquet")
	all := append([]string{"-contract", version, "-kind", kind, "-location", "T", "-out", out, "-table", "t"}, args...)
	_, stderr, rc := runQuiet(t, all...)
	if rc != 0 {
		t.Fatalf("%s %s: exit %d\n%s", version, kind, rc, stderr)
	}
	m := loadManifest(t, out+".manifest.json")
	return landed{m.Output.SHA256, m.Output.Bytes, m.Output.Rows, m.Schema.Fields, m.Schema.Fingerprint}, m, stderr
}

// The same source and contract land the same bytes through v1 and v2:
// split or not, with protection (format-preserving encryption and masking),
// renames and an added column, and with a dropped column, which v2 does not
// ask for and lands as NULL — so with -drop the file differs in that column
// only, and the manifest's fields and fingerprint do not differ at all.
func TestV2LandsWhatV1Lands(t *testing.T) {
	t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))
	protect := `[{"name":"CARD","class":"pci","mode":"fpe"},{"name":"NAME","class":"pii","mode":"mask","mask_keep_last":2}]`
	for _, kind := range []string{"memv2eq", "memv2plain"} {
		for _, splits := range []string{"1", "4"} {
			opts := `{"splits":"` + splits + `"}`
			if kind == "memv2plain" {
				opts = `{}`
			}
			args := []string{"-options", opts, "-tokenize", protect, "-rename", "AMOUNT=amount",
				"-add", "loaded_from:string=test", "-batch-rows", "64"}
			v1, _, _ := landedBy(t, "v1", kind, args...)
			v2, _, log := landedBy(t, "v2", kind, args...)
			if !reflect.DeepEqual(v1, v2) {
				t.Errorf("%s splits=%s: v1 landed %+v\nv2 landed %+v", kind, splits, v1, v2)
			}
			if v1.Rows != 500 || !strings.HasPrefix(v1.SHA256, "sha256:") {
				t.Errorf("%s: %d rows", kind, v1.Rows)
			}
			if !strings.Contains(log, "through contract v2") {
				t.Errorf("%s: v2 did not say how it read: %s", kind, log)
			}
		}
	}
	// With -drop: the same fields, fingerprint and row count; the column is
	// NULL in v2's file.
	args := []string{"-options", `{"splits":"4"}`, "-drop", "CARD,SEEN"}
	v1, m1, _ := landedBy(t, "v1", "memv2eq", args...)
	v2, m2, _ := landedBy(t, "v2", "memv2eq", args...)
	if v1.Rows != v2.Rows || v1.Fingerprint != v2.Fingerprint || !reflect.DeepEqual(v1.Fields, v2.Fields) {
		t.Errorf("-drop: v1 %+v\nv2 %+v", v1, v2)
	}
	rows1, rows2 := parquetRows(t, m1.Output.Path), parquetRows(t, m2.Output.Path)
	for _, r := range rows1 {
		r[2], r[5] = nil, nil // CARD and SEEN
	}
	if len(rows1) != 500 || !reflect.DeepEqual(rows1, rows2) {
		t.Errorf("-drop: v2's file is not v1's with CARD and SEEN NULL; first rows %v and %v", first(rows1), first(rows2))
	}
}

// parquetRows reads a landed file of string columns back as rows.
func parquetRows(t *testing.T, path string) [][]any {
	t.Helper()
	r, err := fileextract.NewParquetReader(path, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	var out [][]any
	for {
		rec, err := r.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		for i := 0; i < int(rec.NumRows()); i++ {
			row := make([]any, rec.NumCols())
			for c := range row {
				col := rec.Column(c).(*array.String)
				if col.IsValid(i) {
					row[c] = col.Value(i)
				}
			}
			out = append(out, row)
		}
	}
	return out
}

// A connector with no v2 side is read through v1 under -contract=v2, and
// lands exactly what v1 lands; an incremental read of it is refused.
func TestV2FallsBackToV1ForAV1Connector(t *testing.T) {
	setDSNFile(t, "pa55word")
	v1, _, _ := landedBy(t, "v1", "memtest")
	v2, _, log := landedBy(t, "v2", "memtest")
	if !reflect.DeepEqual(v1, v2) || !strings.Contains(log, "no contract v2 side; reading it through v1") {
		t.Fatalf("fallback: v1 %+v v2 %+v log %q", v1, v2, log)
	}
	_, stderr, rc := runQuiet(t, "-contract", "v2", "-kind", "memtest", "-location", "T",
		"-out", filepath.Join(t.TempDir(), "x.parquet"), "-watermark-column", "ID")
	if rc != 2 || !strings.Contains(stderr, "needs -contract=v2") {
		t.Fatalf("an incremental v1 read: exit %d: %s", rc, stderr)
	}
}

// An incremental run: the first records the largest version, the second
// continues from it through -since-manifest, and the third from the same
// value given directly; pushed down or evaluated here, the rows are those
// past the bound.
func TestV2IncrementalRuns(t *testing.T) {
	for _, kind := range []string{"memv2eq", "memv2plain"} {
		_, m1, _ := landedBy(t, "v2", kind, "-watermark-column", "VERSION")
		if m1.Output.Rows != 500 || m1.Watermark == nil || m1.Watermark.Value != "1998" {
			t.Fatalf("%s first run: %d rows, watermark %+v", kind, m1.Output.Rows, m1.Watermark)
		}
		prev := filepath.Join(t.TempDir(), "prev.manifest.json")
		m1.Watermark.Value = "1898" // as if the source had grown by 50 rows since
		raw, _ := json.Marshal(m1)
		if err := os.WriteFile(prev, raw, 0o600); err != nil {
			t.Fatal(err)
		}
		_, m2, _ := landedBy(t, "v2", kind, "-watermark-column", "VERSION", "-since-manifest", prev)
		if m2.Output.Rows != 50 || m2.Watermark.Value != "1998" || !strings.HasSuffix(m2.Source.Query, "WHERE VERSION > 1898") {
			t.Fatalf("%s second run: %d rows, watermark %+v, query %q", kind, m2.Output.Rows, m2.Watermark, m2.Source.Query)
		}
		_, m3, _ := landedBy(t, "v2", kind, "-since-watermark-column", "VERSION", "-since-watermark-value", "1998")
		if m3.Output.Rows != 0 || m3.Watermark.Value != "1998" {
			t.Fatalf("%s third run: %d rows, watermark %+v", kind, m3.Output.Rows, m3.Watermark)
		}
	}
}

// ── Out of process ────────────────────────────────────────────────────

// memv2Binary builds testdata/memv2 (the second build in a run comes from
// the build cache).
func memv2Binary(t *testing.T) string {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the process tests install a connector by file name")
	}
	bin := filepath.Join(t.TempDir(), "memv2")
	if out, err := exec.Command("go", "build", "-o", bin, "./testdata/memv2").CombinedOutput(); err != nil {
		t.Fatalf("build testdata/memv2: %v\n%s", err, out)
	}
	return bin
}

// installConnector copies the built connector into a fresh connectors
// directory and returns the directory, the installed path and its SHA-256.
func installConnector(t *testing.T, bin string) (dir, path, sum string) {
	t.Helper()
	raw, err := os.ReadFile(bin)
	if err != nil {
		t.Fatal(err)
	}
	dir = t.TempDir()
	path = filepath.Join(dir, "artio-connector-memv2")
	if err := os.WriteFile(path, raw, 0o755); err != nil {
		t.Fatal(err)
	}
	h := sha256.Sum256(raw)
	return dir, path, hex.EncodeToString(h[:])
}

// An installed connector that speaks protocol 2 is read through it under
// -contract=v2 and through protocol 1 under v1, and both land the same
// bytes. The allow-list is checked and the credential goes to the
// connector on its standard input exactly as for v1: the connector here
// refuses to open without it, and an altered binary is refused before it is
// run.
func TestV2OutOfProcessMatchesV1(t *testing.T) {
	bin := memv2Binary(t)
	dir, path, sum := installConnector(t, bin)
	allow := filepath.Join(t.TempDir(), "allow.sha256")
	if err := os.WriteFile(allow, []byte(sum+"  "+path+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", dir)
	t.Setenv(connectorsAllowEnv, allow)
	setDSNFile(t, "s3cret-pw")

	kinds, _, rc := runQuiet(t, "-kinds")
	if rc != 0 || !strings.Contains(kinds, `"kind":"memv2"`) ||
		!strings.Contains(kinds, `"v2":{"projection":true,"filter":true,"partitions":true,"resume":true,"watermark":true}`) {
		t.Fatalf("-kinds: %d %s", rc, kinds)
	}
	if !connectv2.Native("memv2") {
		t.Fatal("the installed connector has no v2 side: protocol 2 was not offered")
	}

	t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))
	args := []string{"-options", `{"splits":"3","password":"s3cret-pw"}`,
		"-tokenize", `[{"name":"CARD","class":"pci","mode":"fpe"}]`}
	v1, _, log1 := landedBy(t, "v1", "memv2", args...)
	v2, _, log2 := landedBy(t, "v2", "memv2", args...)
	if !reflect.DeepEqual(v1, v2) || v1.Rows != 500 {
		t.Fatalf("v1 landed %+v\nv2 landed %+v", v1, v2)
	}
	if !strings.Contains(log2, "3 split(s)") || strings.Contains(log1+log2, "s3cret-pw") {
		t.Fatalf("logs: %s\n%s", log1, log2)
	}
	_, m, _ := landedBy(t, "v2", "memv2", "-options", `{"password":"s3cret-pw"}`,
		"-since-watermark-column", "VERSION", "-since-watermark-value", "1898")
	if m.Output.Rows != 50 || m.Watermark.Value != "1998" {
		t.Fatalf("incremental over protocol 2: %d rows, %+v", m.Output.Rows, m.Watermark)
	}
	// The manifest records the sandbox the installed connector ran in, as
	// artio-connect decided it at load (the default mode here: on).
	if b := m.Source.Sandbox; b == nil || b.Mode != "on" || b.OS != runtime.GOOS || b.Note == "" {
		t.Fatalf("the installed connector's sandbox in the manifest: %+v", b)
	}

	// Without the credential the connector refuses, and says nothing of it.
	setDSNFile(t, "wrong-pw")
	_, stderr, rc := runQuiet(t, "-contract", "v2", "-kind", "memv2", "-location", "T",
		"-out", filepath.Join(t.TempDir(), "x.parquet"), "-options", `{"password":"s3cret-pw"}`)
	if rc == 0 || strings.Contains(stderr, "s3cret-pw") || strings.Contains(stderr, "wrong-pw") {
		t.Fatalf("a wrong credential: exit %d: %s", rc, stderr)
	}
}

func TestV2OutOfProcessHonoursTheAllowList(t *testing.T) {
	bin := memv2Binary(t)
	dir, path, _ := installConnector(t, bin)
	allow := filepath.Join(t.TempDir(), "allow.sha256")
	if err := os.WriteFile(allow, []byte(strings.Repeat("0", 64)+"  "+path+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", dir)
	t.Setenv(connectorsAllowEnv, allow)
	_, stderr, rc := runQuiet(t, "-contract", "v2", "-kind", "memv2", "-location", "T",
		"-out", filepath.Join(t.TempDir(), "x.parquet"))
	if rc != 2 || !strings.Contains(stderr, "refusing the connectors directory") {
		t.Fatalf("an altered connector under v2: exit %d: %s", rc, stderr)
	}
}

// The compiled-in HANA connector (artio-hana, pinned from its main branch
// until a release carries contract v2) has a v2 side of its own, so
// -contract=v2 reads it through v2 rather than falling back.
func TestTheCompiledInHanaConnectorSpeaksV2(t *testing.T) {
	if !connectv2.Native("hana") {
		t.Fatal("hana has no v2 registration: the artio-hana pin predates contract v2")
	}
	reg, err := connectv2.Lookup("hana")
	if err != nil || !reg.Capabilities.Projection || !reg.Capabilities.Filter || !reg.Capabilities.Partitions {
		t.Fatalf("hana v2: %+v %v", reg.Capabilities, err)
	}
}
