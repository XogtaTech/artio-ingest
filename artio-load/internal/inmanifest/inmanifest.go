// Package inmanifest reads and verifies artio-extract manifests — the JSON
// contract between extract and ingest. Decoupled on purpose: artio-load
// depends on the documented JSON shape, not on artio-extract as a module.
package inmanifest

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
)

type Field struct {
	Name     string `json:"name"`
	Type     string `json:"type"`
	Nullable bool   `json:"nullable"`

	// Target is the column's name in the written file and in the table when the
	// contract renamed it. Empty means the source name.
	Target string `json:"target,omitempty"`

	// Skip means the column was deliberately left out of the written file. It
	// is still described here because the manifest describes the source.
	Skip bool `json:"skip,omitempty"`

	// Generated marks a column the pipeline created. It is in the file like any
	// other, so it is checked against the table like any other.
	Generated bool `json:"generated,omitempty"`
}

// TargetName is what the column is actually called in the Parquet file, which
// is what the table has to be checked against. Checking the source name instead
// would reject every renamed column with "input columns not on table".
func (f Field) TargetName() string {
	if f.Target != "" {
		return f.Target
	}
	return f.Name
}

type Part struct {
	Path   string `json:"path"`
	Bytes  int64  `json:"bytes"`
	SHA256 string `json:"sha256"`
	Rows   int    `json:"rows"`
}

type Manifest struct {
	// ManifestVersion is the format version artio-extract stamps on every
	// document it writes. It was written from the first version and read by
	// nothing: this reader did not have the field, so a document declaring a
	// version this loader has never seen was parsed as though it were the one
	// this loader knows.
	ManifestVersion string `json:"manifest_version"`
	Tool            string `json:"tool"`
	ToolVersion     string `json:"tool_version"`
	Mode            string `json:"mode"`
	Table           string `json:"table"`

	Output struct {
		Path   string `json:"path"`
		Bytes  int64  `json:"bytes"`
		SHA256 string `json:"sha256"`
		Rows   int    `json:"rows"`
		Parts  []Part `json:"parts"`
	} `json:"output"`

	Schema struct {
		Fields      []Field `json:"fields"`
		Fingerprint string  `json:"fingerprint"`
	} `json:"schema"`

	Watermark *struct {
		Column string `json:"column"`
		Value  string `json:"value"`
	} `json:"watermark"`

	Chain struct {
		PrevManifestSHA256 string `json:"prev_manifest_sha256"`
		SelfSHA256         string `json:"self_sha256"`
	} `json:"chain"`
}

// SupportedManifestVersion is the format version of the extract manifest this
// loader reads. A document declaring a different one is refused.
//
// The two tools are deliberately not one module — artio-load depends on the
// documented JSON shape, not on artio-extract's types — and the price of that
// is that nothing makes them agree at compile time. The version is what makes
// them agree at run time, so it has to be read.
const SupportedManifestVersion = "1"

// Load reads and checks an extract manifest.
//
// What the check is for. This document is the whole of the chain between the
// two tools, and it used to be read with a bare json.Unmarshal, which does not
// fail — it fills in zeros. An empty object, a foreign document, a manifest
// whose "rows" field had been renamed by a newer extract: every one of them
// parsed, produced Output.Rows of 0, and the loader answered "the input
// carries no rows; nothing to do" and exited 0. A successful run that loaded
// nothing looks exactly like a successful run over an empty window, and the
// difference is a day's data.
//
// So the reader distinguishes absent from zero. A manifest that says it found
// no rows is a legitimate incremental window and is accepted; a manifest that
// does not say is a manifest whose shape this loader does not understand, and
// it is refused.
//
// The compatibility rule, stated because a persisted format needs one:
// unknown fields are ignored, so a newer artio-extract may add anything it
// likes and older loaders keep working. Removing or renaming a field the
// loader reads is a breaking change and must come with a version bump, which
// this refuses rather than misreads.
func Load(path string) (*Manifest, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is artio-load's -input-manifest flag (both callers, runAppendLike and runUpsert, pass c.inputManifest); parsed as JSON only
	if err != nil {
		return nil, err
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("parse input manifest %s: %w", path, err)
	}
	if err := m.check(b, path); err != nil {
		return nil, err
	}
	return &m, nil
}

// present is the shape of the document as far as the loader depends on it,
// with a pointer for everything whose zero value is meaningful. Decoding
// twice is what tells "absent" from "zero" without hand-walking the JSON.
type present struct {
	ManifestVersion *string `json:"manifest_version"`
	Output          *struct {
		Path *string `json:"path"`
		Rows *int    `json:"rows"`
	} `json:"output"`
	Schema *struct {
		Fields *[]Field `json:"fields"`
	} `json:"schema"`
}

func (m *Manifest) check(b []byte, path string) error {
	var p present
	if err := json.Unmarshal(b, &p); err != nil {
		return fmt.Errorf("parse input manifest %s: %w", path, err)
	}
	switch {
	case p.ManifestVersion == nil:
		return fmt.Errorf("input manifest %s declares no manifest_version: it is not a "+
			"artio-extract manifest, or it was written by a version that predates the field",
			path)
	case *p.ManifestVersion != SupportedManifestVersion:
		return fmt.Errorf("input manifest %s is manifest_version %q and this artio-load reads "+
			"%q: the shape has changed, and reading it as though it had not is how a renamed "+
			"field becomes an empty batch",
			path, *p.ManifestVersion, SupportedManifestVersion)
	case p.Output == nil:
		return fmt.Errorf("input manifest %s has no output: nothing names the files to load", path)
	case p.Output.Rows == nil:
		return fmt.Errorf("input manifest %s does not say how many rows were extracted; a "+
			"missing count and a count of zero are not the same fact, and only one of them "+
			"means there is nothing to load", path)
	case p.Schema == nil || p.Schema.Fields == nil:
		return fmt.Errorf("input manifest %s carries no schema: there is nothing to check the "+
			"table against", path)
	}
	// Zero rows is a legitimate empty window and carries no files. Any other
	// count has to name what to load.
	if *p.Output.Rows != 0 && len(m.DataFiles()) == 1 && m.Output.Path == "" {
		return fmt.Errorf("input manifest %s claims %d rows and names no output path",
			path, *p.Output.Rows)
	}
	return nil
}

// DataFiles returns the manifest's data file list: parts when present,
// otherwise the single output file.
func (m *Manifest) DataFiles() []Part {
	if len(m.Output.Parts) > 0 {
		return m.Output.Parts
	}
	return []Part{{Path: m.Output.Path, Bytes: m.Output.Bytes,
		SHA256: m.Output.SHA256, Rows: m.Output.Rows}}
}

// VerifyLocal re-hashes local input files against the manifest. Call it
// when the files are on the local filesystem (upsert batches). For files
// already in object storage (append mode), verification happened before
// transfer; the digests still travel in the ingest manifest.
func (m *Manifest) VerifyLocal() error {
	for _, p := range m.DataFiles() {
		d, size, err := fileSHA256(p.Path)
		if err != nil {
			return fmt.Errorf("verify %s: %w", p.Path, err)
		}
		if d != p.SHA256 {
			return fmt.Errorf("verify %s: content digest mismatch (extracted data was modified)", p.Path)
		}
		if size != p.Bytes {
			return fmt.Errorf("verify %s: size %d != recorded %d", p.Path, size, p.Bytes)
		}
	}
	return nil
}

func fileSHA256(path string) (string, int64, error) {
	f, err := os.Open(path) // #nosec G304 -- path is a data file listed in the -input-manifest manifest (VerifyLocal is the only caller); opened read-only to re-hash it
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil)), n, nil
}

// BatchKey names the window this manifest covers, rather than the file that
// describes it.
//
// The loader's replay guard was keyed on the SHA-256 of the manifest file, and
// that digest identifies a *run*, not a batch: started_at and completed_at are
// in the bytes, so extracting one window twice produces two digests. That is
// enough to stop a retried ingest step, which reuses the manifest already on
// disk. It is not enough to stop the case the guard exists for — a run that
// committed and then died before recording that it had. The operator reruns
// the contract, the extract runs again over the same window (the failed run
// never moved the watermark), and a guard holding only the file digest lets
// the same rows in a second time.
//
// The window is what two such extractions agree on: the same table and mode,
// continuing from the same predecessor manifest, ending at the same watermark,
// carrying the same number of rows. Timestamps and file paths, which carry the
// run id, are left out because they are properties of the run.
//
// Empty when the manifest has no watermark. A load with no watermark has no
// window, so there is no batch to name, and the file digest stays the only
// key — narrower, but nothing is invented. Two unrelated full extracts of one
// table would otherwise share a key and the second would be refused.
//
// The row count is in the key deliberately. Two extractions of one window that
// disagree on how many rows they found are not the same batch: the source
// changed underneath, and calling the second a replay of the first would drop
// rows that only the second saw.
//
// The predecessor is in the key because a caller that names one with
// -prev-manifest names where the window continues from. artio-run does not:
// see RunBatchKey.
func (m *Manifest) BatchKey() string { return m.batchKey(m.Chain.PrevManifestSHA256) }

// RunBatchKey is BatchKey for a manifest artio-run linked to the run before
// it (-run-chain). That predecessor is history, not the window: it changes
// with every run that succeeds, so extracting one window again after any of
// them would name a new batch and load its rows a second time. The key is the
// one artio-run's manifests had before they were linked, so it also matches
// what earlier versions committed.
func (m *Manifest) RunBatchKey() string { return m.batchKey("") }

func (m *Manifest) batchKey(predecessor string) string {
	if m.Watermark == nil || m.Watermark.Value == "" {
		return ""
	}
	h := sha256.New()
	// Length-prefixed so no combination of field values can be re-split into
	// a different one — a table named "a.b" and a mode "c" must not key the
	// same as a table "a" and a mode "b.c".
	for _, part := range []string{
		m.Table,
		m.Mode,
		predecessor,
		m.Watermark.Column,
		m.Watermark.Value,
		fmt.Sprintf("%d", m.Output.Rows),
	} {
		fmt.Fprintf(h, "%d:%s", len(part), part)
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil))
}
