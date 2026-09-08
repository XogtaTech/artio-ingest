// Package inmanifest reads and verifies snook-extract manifests — the JSON
// contract between extract and ingest. Decoupled on purpose: snook-load
// depends on the documented JSON shape, not on snook-extract as a module.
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
	Tool  string `json:"tool"`
	Mode  string `json:"mode"`
	Table string `json:"table"`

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

func Load(path string) (*Manifest, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var m Manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("parse input manifest %s: %w", path, err)
	}
	return &m, nil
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
	f, err := os.Open(path)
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
func (m *Manifest) BatchKey() string {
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
		m.Chain.PrevManifestSHA256,
		m.Watermark.Column,
		m.Watermark.Value,
		fmt.Sprintf("%d", m.Output.Rows),
	} {
		fmt.Fprintf(h, "%d:%s", len(part), part)
	}
	return "sha256:" + hex.EncodeToString(h.Sum(nil))
}
