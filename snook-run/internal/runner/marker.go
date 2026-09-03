package runner

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// A control file — the marker a sender writes after the data file, whose
// arrival means "complete, run" — is where a feed says what it sent: which
// file, for which day, how many records, with what digest. snook-run reads
// it with -marker: the data file it names becomes the run's source, the
// digest is checked before a byte is decoded, and the record count is
// checked after the extract. A marker that promises 500,000 records and a
// file that holds 499,998 is a failed run, not a warning: the sender said
// what was complete, and it was not.
//
// Every field is optional; a marker with none of them is just the event.
// Nested values are ignored; the run's other parameters come from the
// orchestrator, which read the same file.
type Marker struct {
	Path         string `json:"path"`
	DataFile     string `json:"data_file,omitempty"`
	BusinessDate string `json:"business_date,omitempty"`
	Records      *int64 `json:"records,omitempty"`
	SHA256       string `json:"sha256,omitempty"`
}

func readMarker(path string) (*Marker, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("marker: %w", err)
	}
	var doc struct {
		DataFile     string `json:"data_file"`
		File         string `json:"file"`
		BusinessDate string `json:"business_date"`
		Records      *int64 `json:"records"`
		SHA256       string `json:"sha256"`
	}
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("marker %s is not JSON: %w", path, err)
	}
	m := &Marker{Path: path, BusinessDate: doc.BusinessDate, Records: doc.Records, SHA256: strings.ToLower(strings.TrimSpace(doc.SHA256))}
	if df := firstNonEmpty(doc.DataFile, doc.File); df != "" {
		if !filepath.IsAbs(df) {
			df = filepath.Join(filepath.Dir(path), df)
		}
		m.DataFile = df
	}
	return m, nil
}

func firstNonEmpty(vs ...string) string {
	for _, v := range vs {
		if strings.TrimSpace(v) != "" {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

// verifyDigest checks the data file against the marker's sha256, when it
// names one. Read once, before decoding: a truncated or corrupted file is
// refused for what it is rather than decoded into plausible rubbish.
func (m *Marker) verifyDigest(path string) error {
	if m.SHA256 == "" {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return err
	}
	got := hex.EncodeToString(h.Sum(nil))
	if got != strings.TrimPrefix(m.SHA256, "sha256:") {
		return fmt.Errorf("marker %s says sha256 %s; %s is %s", filepath.Base(m.Path), m.SHA256, filepath.Base(path), got)
	}
	return nil
}

// verifyRecords checks the extract's row count against the marker's.
func (m *Marker) verifyRecords(rows int64) error {
	if m.Records == nil {
		return nil
	}
	if rows != *m.Records {
		return fmt.Errorf("marker %s says %d records; the extract read %d", filepath.Base(m.Path), *m.Records, rows)
	}
	return nil
}
