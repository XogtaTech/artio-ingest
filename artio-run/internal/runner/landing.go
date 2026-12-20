package runner

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// A daily feed is one contract and many files. The contract names where
// the files land and what they look like — a pattern such as
// /landing/card_txn_*.dat — and each run takes the oldest file that has not
// been ingested yet, recording it in the run state the way a table source
// records its watermark. A run that finds nothing new is an empty success,
// the same as a day on which no row moved. Two contracts that differ only
// in a file name are a smell; this is what removes it.
//
// One file per run, deliberately: a run is the unit of evidence, and a
// manifest, a lineage event and a governance bundle that each name one file
// are what a reviewer can follow. A landing directory with three files in it
// is three runs, and a schedule that fires more often than files land costs
// nothing but empty successes.

// landedFile is one ledger entry: the file as it was when ingested. A file
// re-landed with a different size or modification time is a different file.
type landedFile struct {
	Path       string `json:"path"`
	Size       int64  `json:"size"`
	Modified   string `json:"modified"`
	RunID      string `json:"run_id"`
	IngestedAt string `json:"ingested_at"`
	ArchivedTo string `json:"archived_to,omitempty"`
	ArchivedAt string `json:"archived_at,omitempty"`
}

type landingLedger struct {
	Files []landedFile `json:"files"`
}

func ledgerPath(stateRoot, name string) string {
	return filepath.Join(stateRoot, name, "files.json")
}

func readLedger(stateRoot, name string) (*landingLedger, error) {
	l := &landingLedger{}
	raw, err := os.ReadFile(ledgerPath(stateRoot, name))
	if errors.Is(err, os.ErrNotExist) {
		return l, nil
	}
	if err != nil {
		return nil, err
	}
	if err := json.Unmarshal(raw, l); err != nil {
		return nil, fmt.Errorf("landing ledger %s: %w", ledgerPath(stateRoot, name), err)
	}
	return l, nil
}

// sourceFile is the contract field that names the source file for a file
// kind: data for a copybook unload, path for delimited and Parquet files.
// Nil for a source that is not a file.
func sourceFile(c *contract.Contract) *string {
	switch c.Source.Kind {
	case "unload":
		return &c.Source.Data
	case "files":
		return &c.Source.Path
	}
	return nil
}

func isPattern(p string) bool { return strings.ContainsAny(p, "*?[") }

// resolveLanding decides which file this run reads.
//
//   - override names a file outright (-source-file), for a re-run of one day.
//   - a plain path is that file, as before.
//   - a pattern is expanded, sorted by name (dated names sort into days), and
//     the first file the ledger does not hold is the one. None: landed == ""
//     and pattern is set, which the caller reports as nothing landed.
func resolveLanding(c *contract.Contract, stateRoot, override string) (landed, pattern string, err error) {
	sf := sourceFile(c)
	if sf == nil {
		return "", "", nil
	}
	if override != "" {
		if _, err := os.Stat(override); err != nil {
			return "", "", fmt.Errorf("-source-file: %w", err)
		}
		if isPattern(*sf) {
			pattern = *sf
		}
		return override, pattern, nil
	}
	if !isPattern(*sf) {
		return "", "", nil
	}
	pattern = *sf
	matches, err := filepath.Glob(pattern)
	if err != nil {
		return "", pattern, fmt.Errorf("source pattern %q: %w", pattern, err)
	}
	sort.Strings(matches)
	ledger, err := readLedger(stateRoot, c.Name)
	if err != nil {
		return "", pattern, err
	}
	for _, m := range matches {
		st, err := os.Stat(m)
		if err != nil || st.IsDir() {
			continue
		}
		if ledger.holds(m, st.Size(), st.ModTime()) {
			continue
		}
		return m, pattern, nil
	}
	return "", pattern, nil
}

func (l *landingLedger) holds(path string, size int64, mod time.Time) bool {
	for _, f := range l.Files {
		if f.Path == path && f.Size == size && f.Modified == mod.UTC().Format(time.RFC3339Nano) {
			return true
		}
	}
	return false
}

// recordsRun reports whether a run's file is already in the ledger.
func (l *landingLedger) recordsRun(runID string) bool {
	for _, f := range l.Files {
		if f.RunID == runID {
			return true
		}
	}
	return false
}

// recordLanded appends the file this run ingested to the ledger. Written
// after the ingest commits and before `latest` moves, so a run that fails
// between the two is retried against the same file, not the next one.
func recordLanded(stateRoot, name, path, runID string) error {
	st, err := os.Stat(path)
	if err != nil {
		return err
	}
	l, err := readLedger(stateRoot, name)
	if err != nil {
		return err
	}
	l.Files = append(l.Files, landedFile{
		Path: path, Size: st.Size(), Modified: st.ModTime().UTC().Format(time.RFC3339Nano),
		RunID: runID, IngestedAt: time.Now().UTC().Format(time.RFC3339),
	})
	raw, err := json.MarshalIndent(l, "", "  ")
	if err != nil {
		return err
	}
	tmp := ledgerPath(stateRoot, name) + ".tmp"
	// 0600, not 0644. A landing ledger names every file ingested for a
	// contract, with sizes and timestamps — the shape of a customer's data
	// estate rather than its contents, which is still not something a local
	// reader is owed. The 0700 parent already keeps them out; this makes the
	// file safe on its own rather than safe because of where it sits.
	if err := os.WriteFile(tmp, append(raw, '\n'), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, ledgerPath(stateRoot, name))
}

// withSourceFile is the contract with its source file set to the one this
// run reads. A copy: the loaded contract is what was authored, and stays so.
func withSourceFile(c *contract.Contract, path string) *contract.Contract {
	cc := *c
	switch cc.Source.Kind {
	case "unload":
		cc.Source.Data = path
	case "files":
		cc.Source.Path = path
	}
	return &cc
}

// Archived is what Archive did for one file.
type Archived struct {
	From  string `json:"from"`
	To    string `json:"to"`
	RunID string `json:"run_id"`
}

// Archive moves every file the ledger records as ingested, and that still
// sits where it landed, into dir. The ledger entry keeps the file's original
// path — that is what the runs' manifests and lineage name — and gains where
// it went and when. A file already moved, or gone, is left alone; a name
// already taken in the archive is disambiguated with the run id, so two
// landings of the same name never overwrite each other.
//
// A separate command rather than part of the run: the file stays where it
// landed until an operator's job says the day is done, and a re-run of the
// day (-source-file) reads it from where the manifest says it was.
func Archive(stateRoot, name, dir string) ([]Archived, error) {
	l, err := readLedger(stateRoot, name)
	if err != nil {
		return nil, err
	}
	if len(l.Files) == 0 {
		return nil, nil
	}
	if err := os.MkdirAll(dir, 0o755); err != nil { // #nosec G301 -- output directory read by the next stage (loader, shipper or operator); 0755 is deliberate and holds no secret
		return nil, err
	}
	var moved []Archived
	for i := range l.Files {
		f := &l.Files[i]
		if f.ArchivedTo != "" {
			continue
		}
		st, err := os.Stat(f.Path)
		if err != nil || st.IsDir() {
			continue
		}
		if st.Size() != f.Size || st.ModTime().UTC().Format(time.RFC3339Nano) != f.Modified {
			// Not the file that was ingested: a re-landing under the same
			// name, waiting for its own run. Leave it for that run.
			continue
		}
		dest := filepath.Join(dir, filepath.Base(f.Path))
		if _, err := os.Stat(dest); err == nil {
			ext := filepath.Ext(dest)
			dest = strings.TrimSuffix(dest, ext) + "." + f.RunID + ext
		}
		if err := os.Rename(f.Path, dest); err != nil {
			return moved, fmt.Errorf("archive %s: %w", f.Path, err)
		}
		f.ArchivedTo = dest
		f.ArchivedAt = time.Now().UTC().Format(time.RFC3339)
		moved = append(moved, Archived{From: f.Path, To: dest, RunID: f.RunID})
	}
	raw, err := json.MarshalIndent(l, "", "  ")
	if err != nil {
		return moved, err
	}
	tmp := ledgerPath(stateRoot, name) + ".tmp"
	// 0600, not 0644. A landing ledger names every file ingested for a
	// contract, with sizes and timestamps — the shape of a customer's data
	// estate rather than its contents, which is still not something a local
	// reader is owed. The 0700 parent already keeps them out; this makes the
	// file safe on its own rather than safe because of where it sits.
	if err := os.WriteFile(tmp, append(raw, '\n'), 0o600); err != nil {
		return moved, err
	}
	return moved, os.Rename(tmp, ledgerPath(stateRoot, name))
}

// archiveFile moves one ingested file into dir and records where it went in
// the ledger (adding an entry if the file was named outright rather than
// taken from a pattern). The end of a successful run, when the contract
// names an archive.
func archiveFile(stateRoot, name, path, runID, dir string) (string, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil { // #nosec G301 -- output directory read by the next stage (loader, shipper or operator); 0755 is deliberate and holds no secret
		return "", err
	}
	st, err := os.Stat(path)
	if err != nil {
		return "", err
	}
	dest := filepath.Join(dir, filepath.Base(path))
	if _, err := os.Stat(dest); err == nil {
		ext := filepath.Ext(dest)
		dest = strings.TrimSuffix(dest, ext) + "." + runID + ext
	}
	if err := os.Rename(path, dest); err != nil {
		return "", err
	}
	l, err := readLedger(stateRoot, name)
	if err != nil {
		return dest, err
	}
	now := time.Now().UTC().Format(time.RFC3339)
	found := false
	for i := range l.Files {
		f := &l.Files[i]
		if f.Path == path && f.RunID == runID {
			f.ArchivedTo, f.ArchivedAt = dest, now
			found = true
		}
	}
	if !found {
		l.Files = append(l.Files, landedFile{
			Path: path, Size: st.Size(), Modified: st.ModTime().UTC().Format(time.RFC3339Nano),
			RunID: runID, IngestedAt: now, ArchivedTo: dest, ArchivedAt: now,
		})
	}
	raw, err := json.MarshalIndent(l, "", "  ")
	if err != nil {
		return dest, err
	}
	if err := os.MkdirAll(filepath.Join(stateRoot, name), 0o755); err != nil { // #nosec G301 -- output directory read by the next stage (loader, shipper or operator); 0755 is deliberate and holds no secret
		return dest, err
	}
	tmp := ledgerPath(stateRoot, name) + ".tmp"
	// 0600, not 0644. A landing ledger names every file ingested for a
	// contract, with sizes and timestamps — the shape of a customer's data
	// estate rather than its contents, which is still not something a local
	// reader is owed. The 0700 parent already keeps them out; this makes the
	// file safe on its own rather than safe because of where it sits.
	if err := os.WriteFile(tmp, append(raw, '\n'), 0o600); err != nil {
		return dest, err
	}
	return dest, os.Rename(tmp, ledgerPath(stateRoot, name))
}
