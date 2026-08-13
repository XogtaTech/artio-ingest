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
