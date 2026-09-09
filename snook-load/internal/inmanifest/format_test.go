package inmanifest

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The extract manifest is a persisted format, and this is its contract.
//
// It is written by one binary and read by another, on purpose: snook-load
// depends on the documented JSON shape rather than on snook-extract's types,
// so the two can be deployed and upgraded apart. The price is that nothing
// makes them agree at compile time, and what filled that gap was a bare
// json.Unmarshal — which does not disagree with anything. It fills in zeros.
//
// That is what makes format drift a correctness problem rather than an
// operational one. An empty object, a foreign document, a manifest whose
// "rows" had been renamed by a newer extract: each parsed, each produced
// Output.Rows of 0, and the loader answered "the input carries no rows;
// nothing to do" and exited 0. A run that loaded a day's data and a run that
// silently loaded nothing were the same successful run.
//
// The rule the reader now holds to:
//
//   - A field the loader reads must be present. Absent and zero are different
//     facts, and only one of them means there is nothing to load.
//   - Unknown fields are ignored, so a newer extract may add whatever it likes
//     and older loaders keep working.
//   - Removing or renaming a field the loader reads is a breaking change and
//     needs manifest_version raised, which is refused rather than misread.

// Documents actually written by snook-extract, kept so that a change to this
// reader is checked against artifacts rather than against fixtures written by
// the same person making the change. Captured from the scale run of
// 2026-08-13; the DSN in them is the unexpanded ${PARQ_DSN} placeholder.
func TestEveryCapturedManifestStillLoads(t *testing.T) {
	files, err := filepath.Glob("testdata/*.json")
	if err != nil {
		t.Fatal(err)
	}
	if len(files) == 0 {
		t.Fatal("no captured manifests: this test proves nothing without them")
	}
	for _, f := range files {
		m, err := Load(f)
		if err != nil {
			t.Errorf("%s was written by snook-extract and this loader will not read it: %v", f, err)
			continue
		}
		if m.ManifestVersion != SupportedManifestVersion {
			t.Errorf("%s declares version %q", f, m.ManifestVersion)
		}
		if m.Output.Rows == 0 || len(m.DataFiles()) == 0 || m.Schema.Fingerprint == "" {
			t.Errorf("%s loaded but came back empty: rows=%d files=%d fingerprint=%q",
				f, m.Output.Rows, len(m.DataFiles()), m.Schema.Fingerprint)
		}
	}
}

func write(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "m.json")
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}

	return p
}

// A document whose shape this loader does not understand must be refused, and
// the refusal must name what is missing. Every one of these used to load.
func TestShapeDriftIsRefusedRatherThanReadAsAnEmptyBatch(t *testing.T) {
	for _, c := range []struct{ name, body, mentions string }{
		{"an empty object", `{}`, "manifest_version"},
		{"a document that is not a manifest", `{"hello":"world"}`, "manifest_version"},
		{
			"a manifest predating the version field",
			`{"tool":"snook-extract","mode":"append","table":"raw.t",
			  "output":{"path":"/x.parquet","rows":5000},
			  "schema":{"fields":[{"name":"id","type":"string"}]}}`,
			"manifest_version",
		},
		{
			// The case that motivates presence over value: a newer extract
			// renames the count, every other field still parses, and the
			// loader sees a batch of nothing.
			"the row count renamed",
			`{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
			  "output":{"path":"/x.parquet","row_count":5000},
			  "schema":{"fields":[{"name":"id","type":"string"}]}}`,
			"how many rows",
		},
		{
			"the output object restructured",
			`{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
			  "outputs":[{"path":"/x.parquet","rows":5000}],
			  "schema":{"fields":[{"name":"id","type":"string"}]}}`,
			"no output",
		},
		{
			"the schema dropped",
			`{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
			  "output":{"path":"/x.parquet","rows":5000}}`,
			"no schema",
		},
		{
			"rows claimed and no file named",
			`{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
			  "output":{"rows":5000},
			  "schema":{"fields":[{"name":"id","type":"string"}]}}`,
			"names no output path",
		},
	} {
		t.Run(c.name, func(t *testing.T) {
			m, err := Load(write(t, c.body))
			if err == nil {
				t.Fatalf("accepted, rows=%d — the loader would report nothing to do and exit 0",
					m.Output.Rows)
			}
			if !strings.Contains(err.Error(), c.mentions) {
				t.Errorf("refused with %q, which does not mention %q", err, c.mentions)
			}
		})
	}
}

// A version this loader has never seen is refused, because the shape behind it
// is unknown and reading it as version 1 is how a renamed field becomes an
// empty batch. This is the whole reason the writer stamps a version, and until
// now this reader did not have the field at all.
func TestAVersionThisLoaderDoesNotKnowIsRefused(t *testing.T) {
	body := `{"manifest_version":"2","tool":"snook-extract","mode":"append","table":"raw.t",
	  "output":{"path":"/x.parquet","rows":5000},
	  "schema":{"fields":[{"name":"id","type":"string"}]}}`
	_, err := Load(write(t, body))
	if err == nil {
		t.Fatal("a version-2 manifest was read as though it were version 1")
	}
	if !strings.Contains(err.Error(), "manifest_version") {
		t.Errorf("refused with %q, which does not say the version is the problem", err)
	}
}

// The other half of the rule: an extract that found nothing is not drift, and
// must load. Refusing it would turn an empty incremental window into a failed
// run, which is the same conflation in the opposite direction.
func TestAnEmptyWindowLoads(t *testing.T) {
	body := `{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
	  "output":{"path":"","bytes":0,"sha256":"","rows":0},
	  "schema":{"fields":[{"name":"id","type":"string"}]},
	  "watermark":{"column":"day","value":"2026-09-08"}}`
	m, err := Load(write(t, body))
	if err != nil {
		t.Fatalf("an extract over an empty window was refused: %v", err)
	}
	if m.Output.Rows != 0 {
		t.Errorf("rows = %d, want 0", m.Output.Rows)
	}
}

// Forward compatibility, which is the reason unknown fields are ignored rather
// than rejected: a newer snook-extract must be able to add to the document
// without every older loader in the estate refusing it. This is the deliberate
// asymmetry — additions are free, removals need a version.
func TestFieldsThisLoaderHasNeverHeardOfAreIgnored(t *testing.T) {
	body := `{"manifest_version":"1","tool":"snook-extract","mode":"append","table":"raw.t",
	  "output":{"path":"/x.parquet","bytes":10,"sha256":"sha256:aa","rows":7,
	            "something_new":{"nested":[1,2,3]}},
	  "schema":{"fields":[{"name":"id","type":"string"}]},
	  "a_field_from_the_future":"whatever it likes"}`
	m, err := Load(write(t, body))
	if err != nil {
		t.Fatalf("a manifest carrying new fields was refused: %v", err)
	}
	if m.Output.Rows != 7 {
		t.Errorf("rows = %d, want 7 — the fields it did understand were not read", m.Output.Rows)
	}
}

// Every optional structure in the format, none of which any captured artifact
// exercises: all 310 manifests from the scale run are the same plain shape, so
// parts, watermarks and the rest have only ever been read from documents
// written to test them. Said out loud because "the golden corpus passes" would
// otherwise sound like more coverage than it is.
func TestTheOptionalStructuresRoundTrip(t *testing.T) {
	body := `{"manifest_version":"1","tool":"snook-extract","tool_version":"x","mode":"sql",
	  "table":"raw.t",
	  "output":{"path":"/x","bytes":30,"sha256":"sha256:all","rows":9,
	    "parts":[{"path":"/p0","bytes":10,"sha256":"sha256:p0","rows":4},
	             {"path":"/p1","bytes":20,"sha256":"sha256:p1","rows":5}]},
	  "schema":{"fields":[
	    {"name":"id","type":"string","nullable":false},
	    {"name":"src","type":"string","target":"renamed"},
	    {"name":"gone","type":"string","skip":true},
	    {"name":"made","type":"string","generated":true}],
	   "fingerprint":"sha256:fp"},
	  "watermark":{"column":"day","value":"2026-09-08"},
	  "chain":{"prev_manifest_sha256":"sha256:prev","self_sha256":"sha256:self"}}`
	m, err := Load(write(t, body))
	if err != nil {
		t.Fatal(err)
	}
	if parts := m.DataFiles(); len(parts) != 2 || parts[1].Rows != 5 {
		t.Errorf("parts = %+v, want the two the document names", parts)
	}
	if m.Watermark == nil || m.Watermark.Value != "2026-09-08" {
		t.Errorf("watermark = %+v", m.Watermark)
	}
	if m.Chain.PrevManifestSHA256 != "sha256:prev" {
		t.Errorf("chain = %+v", m.Chain)
	}
	// A renamed column is checked against the table under its target name; a
	// skipped one is described here and is not in the file.
	want := map[string]string{"id": "id", "src": "renamed", "gone": "gone", "made": "made"}
	for _, f := range m.Schema.Fields {
		if got := f.TargetName(); got != want[f.Name] {
			t.Errorf("%s: target name %q, want %q", f.Name, got, want[f.Name])
		}
	}
	if !m.Schema.Fields[2].Skip || !m.Schema.Fields[3].Generated {
		t.Error("skip and generated did not survive the decode")
	}
	// And the batch key is derivable from it, which is what the replay guard
	// rests on — a format change that dropped the watermark would silently
	// take the guard with it.
	if m.BatchKey() == "" {
		t.Error("a manifest with a watermark produced no batch key")
	}
}

// The captured artifacts are real JSON in the shape the writer emits; if one
// were edited into something invalid the tests above would still pass on the
// others. This says the corpus itself is what it claims to be.
func TestTheCapturedCorpusIsWhatItClaims(t *testing.T) {
	files, _ := filepath.Glob("testdata/*.json")
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		var raw map[string]any
		if err := json.Unmarshal(b, &raw); err != nil {
			t.Errorf("%s is not valid JSON: %v", f, err)
			continue
		}
		if raw["tool"] != "snook-extract" {
			t.Errorf("%s was not written by snook-extract (tool=%v)", f, raw["tool"])
		}
		if dsn, _ := raw["source"].(map[string]any); dsn != nil {
			if s, _ := dsn["dsn"].(string); s != "" && !strings.HasPrefix(s, "${") {
				t.Errorf("%s carries a resolved DSN rather than a placeholder", f)
			}
		}
	}
}
