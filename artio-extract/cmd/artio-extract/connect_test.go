package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	connect "github.com/XogtaTech/artio-connect"

	"github.com/XogtaTech/artio-extract/internal/manifest"
)

// memSource is a connector written against nothing but artio-connect: three
// rows, one with an absent value, and a credential it insists on.
type memSource struct {
	rows [][]string
	i    int
}

func (m *memSource) Columns() []string { return []string{"ID", "NAME", "NOTE"} }
func (m *memSource) Next() ([]string, []bool, error) {
	if m.i >= len(m.rows) {
		return nil, nil, connect.EOF
	}
	r := m.rows[m.i]
	m.i++
	return r, []bool{true, true, r[2] != ""}, nil
}
func (m *memSource) Close() error { return nil }

var gotCredential string

func init() {
	connect.Register(connect.Registration{
		Kind: "memtest", Contract: connect.Version, Describe: "in-memory rows for tests",
		Open: func(_ context.Context, cfg connect.Config) (connect.Source, error) {
			c, err := cfg.Credential()
			if err != nil {
				return nil, err
			}
			gotCredential = c
			return &memSource{rows: [][]string{{"1", "ADA", "x"}, {"2", "BOB", ""}, {"3", "CY", "y"}}}, nil
		},
		Tables: func(context.Context, connect.Config) ([]connect.Table, error) {
			return []connect.Table{{Schema: "EMR", Name: "PATIENT", Kind: "table"}}, nil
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
		return runConnect([]string{"-kind", "memtest", "-location", "EMR.PATIENT", "-out", out,
			"-options", `{"host":"h:1"}`, "-table", "emr_patient", "-rename", "NAME=name", "-drop", "NOTE"})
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
	if m.Output.Rows != 3 || m.Source.Driver != "memtest" || m.Source.Query != "EMR.PATIENT" || m.Source.Host != "h:1" {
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
		return runConnect([]string{"-kind", "memtest", "-location", "EMR.PATIENT", "-out", out,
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
		return runConnect([]string{"-kind", "memtest", "-location", "EMR.PATIENT", "-sample", "2"})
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
	body, rc = stdoutOf(t, func() int { return runConnect([]string{"-kind", "memtest", "-list-tables"}) })
	if rc != 0 || !strings.Contains(body, `"qualified":"EMR.PATIENT"`) {
		t.Fatalf("tables: exit %d %s", rc, body)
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
