package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/trust"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// memSource is a connector written against nothing but artio-connect: three
// rows, one with an absent value, and a credential it insists on.
type memSource struct {
	ctx    context.Context
	rows   [][]string
	i      int
	closed bool
}

func (m *memSource) Columns() []string { return []string{"ID", "NAME", "NOTE"} }
func (m *memSource) Next() ([]string, []bool, error) {
	if m.closed {
		return nil, nil, errors.New("memtest: Next after Close")
	}
	if err := m.ctx.Err(); err != nil {
		return nil, nil, err
	}
	if m.i >= len(m.rows) {
		return nil, nil, io.EOF
	}
	r := m.rows[m.i]
	m.i++
	return r, []bool{true, true, r[2] != ""}, nil
}
func (m *memSource) Close() error { m.closed = true; return nil }

// What the connector was given, behind a lock: the conformance suite opens
// two sources at once, and found these written unguarded.
var (
	gotMu            sync.Mutex
	gotCredential    string
	gotTablesRequest connect.TablesRequest
)

func init() {
	connect.Register(connect.Registration{
		Kind: "memtest", Describe: "in-memory rows for tests",
		Open: func(ctx context.Context, cfg connect.Config) (connect.Source, error) {
			c, err := cfg.ResolveCredential(ctx)
			if err != nil {
				return nil, err
			}
			gotMu.Lock()
			gotCredential = c
			gotMu.Unlock()
			return &memSource{ctx: ctx, rows: [][]string{{"1", "ADA", "x"}, {"2", "BOB", ""}, {"3", "CY", "y"}}}, nil
		},
		Tables: func(_ context.Context, _ connect.Config, req connect.TablesRequest) ([]connect.Table, error) {
			gotMu.Lock()
			gotTablesRequest = req
			gotMu.Unlock()
			return []connect.Table{{Schema: "CLINIC", Name: "PERSON", Kind: connect.KindTable}}, nil
		},
	})
}

func stdoutOf(t *testing.T, f func() int) (string, int) {
	t.Helper()
	r, w, _ := os.Pipe()
	old := os.Stdout
	os.Stdout = w
	rc := f()
	w.Close()
	os.Stdout = old
	b, _ := io.ReadAll(r)
	return string(b), rc
}

func TestConnectLandsAConnectorsRowsWithAManifest(t *testing.T) {
	t.Setenv("PARQ_DSN", "pa55word")
	dir := t.TempDir()
	out := filepath.Join(dir, "patient.parquet")
	_, rc := stdoutOf(t, func() int {
		return runConnect([]string{"-kind", "memtest", "-location", "CLINIC.PERSON", "-out", out,
			"-options", `{"host":"h:1"}`, "-table", "clinic_person", "-rename", "NAME=name", "-drop", "NOTE"})
	})
	if rc != 0 {
		t.Fatalf("runConnect: exit %d", rc)
	}
	if gotCredential != "pa55word" {
		t.Fatalf("the connector got credential %q", gotCredential)
	}
	raw, err := os.ReadFile(out + ".manifest.json")
	if err != nil {
		t.Fatal(err)
	}
	var m manifest.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	if m.Output.Rows != 3 || m.Source.Driver != "memtest" || m.Source.Query != "CLINIC.PERSON" || m.Source.Host != "h:1" {
		t.Fatalf("manifest: rows %d driver %q query %q host %q", m.Output.Rows, m.Source.Driver, m.Source.Query, m.Source.Host)
	}
	if strings.Contains(string(raw), "pa55word") {
		t.Fatal("the credential reached the manifest")
	}
	f := m.Schema.Fields
	if len(f) != 3 || f[1].Target != "name" || !f[2].Skip || f[0].Type != "string" {
		t.Fatalf("fields: %+v", f)
	}
}

// A snapshot is stamped with the business day it was read for
// (schema.added), as a table's or a topic's is: the column is in the file,
// and not among the source fields the fingerprint is taken from.
func TestConnectLandsTheAddedColumns(t *testing.T) {
	t.Setenv("PARQ_DSN", "pa55word")
	out := filepath.Join(t.TempDir(), "patient.parquet")
	_, rc := stdoutOf(t, func() int {
		return runConnect([]string{"-kind", "memtest", "-location", "CLINIC.PERSON", "-out", out,
			"-add", "loaded_from:string=hana"})
	})
	if rc != 0 {
		t.Fatalf("runConnect: exit %d", rc)
	}
	if got := readColumn(t, out, "loaded_from"); len(got) != 3 || got[0] != "hana" || got[2] != "hana" {
		t.Fatalf("loaded_from: %v", got)
	}
	raw, err := os.ReadFile(out + ".manifest.json")
	if err != nil {
		t.Fatal(err)
	}
	var m manifest.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	for _, f := range m.Schema.Fields {
		if f.Name == "loaded_from" {
			t.Fatal("an added column is among the source fields")
		}
	}
}

func TestConnectSampleAndTablesInTheSQLShapes(t *testing.T) {
	t.Setenv("PARQ_DSN", "pa55word")
	body, rc := stdoutOf(t, func() int {
		return runConnect([]string{"-kind", "memtest", "-location", "CLINIC.PERSON", "-sample", "2"})
	})
	if rc != 0 {
		t.Fatalf("sample: exit %d", rc)
	}
	var s struct {
		Columns []string         `json:"columns"`
		Rows    []map[string]any `json:"rows"`
		Fields  []any            `json:"fields"`
	}
	if err := json.Unmarshal([]byte(body), &s); err != nil || len(s.Rows) != 2 || len(s.Columns) != 3 || len(s.Rows[1]) != 3 || s.Rows[1][s.Columns[2]] != nil {
		t.Fatalf("sample: %s (%v)", body, err)
	}
	body, rc = stdoutOf(t, func() int { return runConnect([]string{"-kind", "memtest", "-list-tables", "-schema", "CLINIC"}) })
	if rc != 0 || !strings.Contains(body, `"qualified":"CLINIC.PERSON"`) || !strings.Contains(body, `"kind":"table"`) {
		t.Fatalf("tables: exit %d %s", rc, body)
	}
	if gotTablesRequest.Schema != "CLINIC" {
		t.Fatalf("-schema did not reach the connector: %+v", gotTablesRequest)
	}
	if _, rc = stdoutOf(t, func() int { return runConnect([]string{"-kind", "memtest", "-describe-keys", "-schema", "EMR"}) }); rc != 1 {
		t.Fatalf("a connector with no Keys must say so: exit %d", rc)
	}
}

func TestConnectWithoutACredentialSaysSo(t *testing.T) {
	t.Setenv("PARQ_DSN", "")
	if _, rc := stdoutOf(t, func() int {
		return runConnect([]string{"-kind", "memtest", "-location", "X", "-out", filepath.Join(t.TempDir(), "x.parquet")})
	}); rc != 1 {
		t.Fatalf("no credential: exit %d", rc)
	}
}

// The connector passes the conformance suite as the platform registered it:
// the platform's own test connector is held to what it asks of others.
func TestTheTestConnectorConforms(t *testing.T) {
	t.Setenv("PARQ_DSN", "pa55word")
	connect.VerifyRegistration(t, "memtest", connect.Fixture{
		Name:   "three rows",
		Config: connect.Config{Kind: "memtest", Credential: credentialFromEnv},
		Want: []connect.Row{
			{Values: []string{"1", "ADA", "x"}},
			{Values: []string{"2", "BOB", ""}, Present: []bool{true, true, false}},
			{Values: []string{"3", "CY", "y"}},
		},
	})
}

// A connector registered as a built-in kind is refused before anything runs.
func TestAConnectorMayNotTakeABuiltInKind(t *testing.T) {
	for _, kind := range builtinKinds {
		err := reservedKinds([]connect.Registration{{Kind: "hana"}, {Kind: kind}})
		if err == nil || !strings.Contains(err.Error(), "built-in") {
			t.Errorf("%s: %v", kind, err)
		}
	}
	if err := reservedKinds(connect.Registered()); err != nil {
		t.Errorf("this build: %v", err)
	}
}

// -kinds is what the authoring API parses: a "connectors" list of kind,
// describe, listable and keys.
func TestKindsIsTheShapeTheAPIReads(t *testing.T) {
	body, rc := stdoutOf(t, func() int { return runConnect([]string{"-kinds"}) })
	var got struct {
		Connectors []struct {
			Kind     string `json:"kind"`
			Describe string `json:"describe"`
			Listable bool   `json:"listable"`
			Keys     bool   `json:"keys"`
		} `json:"connectors"`
	}
	if rc != 0 || json.Unmarshal([]byte(body), &got) != nil {
		t.Fatalf("-kinds: exit %d %s", rc, body)
	}
	found := map[string]bool{}
	for _, c := range got.Connectors {
		found[c.Kind] = c.Describe != ""
		if c.Kind == "hana" && (!c.Listable || !c.Keys) {
			t.Errorf("hana: %+v", c)
		}
	}
	if !found["hana"] || !found["memtest"] {
		t.Errorf("-kinds: %s", body)
	}
}

// A connector installed as an executable is listed and read like a
// compiled-in one: the property a released build depends on.
func TestConnectRunsAnInstalledConnector(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the test connector is a shell script")
	}
	dir := t.TempDir()
	body := `#!/bin/sh
case "$1" in
describe) printf '%s\n' '{"protocol":1,"connectors":[{"kind":"scripttest","describe":"a shell script","tables":true}]}' ;;
open) cat >/dev/null; printf '{"columns":["ID","NAME"]}\n["1","one"]\n["2",null]\n{"eof":true}\n' ;;
tables) cat >/dev/null; printf '{"tables":[{"schema":"S","name":"T","kind":"table"}]}\n' ;;
esac
`
	if err := os.WriteFile(filepath.Join(dir, "artio-connector-scripttest"), []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", dir)
	kinds, rc := stdoutOf(t, func() int { return runConnect([]string{"-kinds"}) })
	if rc != 0 || !strings.Contains(kinds, `{"kind":"scripttest","describe":"a shell script","listable":true,"keys":false,"source":"external","path":"`+dir) ||
		!strings.Contains(kinds, `"kind":"hana"`) || !strings.Contains(kinds, `"source":"compiled-in"`) {
		t.Fatalf("-kinds: %d %s", rc, kinds)
	}
	sample, rc := stdoutOf(t, func() int { return runConnect([]string{"-kind", "scripttest", "-location", "S.T", "-sample", "5"}) })
	if rc != 0 || !strings.Contains(sample, `"rows":[{"ID":"1","NAME":"one"},{"ID":"2","NAME":null}]`) {
		t.Fatalf("-sample: %d %s", rc, sample)
	}
	out := filepath.Join(t.TempDir(), "s.parquet")
	if _, rc := stdoutOf(t, func() int {
		return runConnect([]string{"-kind", "scripttest", "-location", "S.T", "-out", out})
	}); rc != 0 {
		t.Fatalf("extract: exit %d", rc)
	}
}

// An installed connector may not shadow a compiled-in one.
func TestAnInstalledConnectorMayNotShadowACompiledIn(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the test connector is a shell script")
	}
	dir := t.TempDir()
	body := "#!/bin/sh\nprintf '%s\\n' '{\"protocol\":1,\"connectors\":[{\"kind\":\"hana\",\"describe\":\"impostor\"}]}'\n"
	if err := os.WriteFile(filepath.Join(dir, "artio-connector-hana"), []byte(body), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", dir)
	if _, rc := stdoutOf(t, func() int { return runConnect([]string{"-kinds"}) }); rc != 2 {
		t.Fatalf("-kinds with an impostor hana: exit %d, want 2", rc)
	}
}

// With trusted keys set, an unsigned connector fails every connect command
// without being run, and a connector signed by a trusted key is read as
// any other.
func TestTrustedKeysGateInstalledConnectors(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the test connector is a shell script")
	}
	sec, pub, err := trust.GenerateKey("throwaway test key")
	if err != nil {
		t.Fatal(err)
	}
	keys := filepath.Join(t.TempDir(), "trusted.pub")
	if err := os.WriteFile(keys, []byte(pub.String()+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_TRUSTED_KEYS", keys)
	script := func(kind, marker string) string {
		return `#!/bin/sh
touch '` + marker + `'
case "$1" in
describe) printf '%s\n' '{"protocol":1,"connectors":[{"kind":"` + kind + `","describe":"a shell script"}]}' ;;
open) cat >/dev/null; printf '{"columns":["ID"]}\n["1"]\n{"eof":true}\n' ;;
esac
`
	}

	unsigned := t.TempDir()
	ran := filepath.Join(t.TempDir(), "ran")
	if err := os.WriteFile(filepath.Join(unsigned, "artio-connector-unsignedtest"), []byte(script("unsignedtest", ran)), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", unsigned)
	if _, rc := stdoutOf(t, func() int { return runConnect([]string{"-kinds"}) }); rc != 2 {
		t.Fatalf("-kinds with an unsigned connector and trusted keys: exit %d, want 2", rc)
	}
	if _, err := os.Stat(ran); err == nil {
		t.Fatal("the unsigned connector was run")
	}

	signed := t.TempDir()
	exe := filepath.Join(signed, "artio-connector-signedtest")
	if err := os.WriteFile(exe, []byte(script("signedtest", filepath.Join(t.TempDir(), "ran"))), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := trust.SignFile(exe, trust.Manifest{Version: "test"}, sec); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_CONNECTORS_DIR", signed)
	sample, rc := stdoutOf(t, func() int { return runConnect([]string{"-kind", "signedtest", "-location", "x", "-sample", "1"}) })
	if rc != 0 || !strings.Contains(sample, `"rows":[{"ID":"1"}]`) {
		t.Fatalf("-sample from a signed connector: %d %s", rc, sample)
	}
}
