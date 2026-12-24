package runner

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
)

// The manifest chain: each run's extract manifest records the digest of the
// one before it, so a manifest edited or removed afterwards no longer matches
// what the next one says about it.
//
// The previous manifest is the one previousExtractManifest answers with — the
// newest run that succeeded and extracted, by the `latest` pointer the
// checkpoint already keeps — or, when this run began by replaying a batch an
// earlier run left owed, that batch's: its rows are in the destination now.
//
// Three outcomes, and they are kept apart. first is a verified first run.
// linked names the previous run and its digest. break is an earlier run that
// cannot be linked to, with the reason. A break is recorded and the run goes
// on, and the reason is what the chain is for: it is evidence about runs, and
// the runner never holds rows back for evidence (an undelivered bundle, an
// unreachable lineage collector) but always says what is missing. Refusing
// would also be permanent, because a lost manifest cannot be made again. What
// the runner does refuse is reading from a checkpoint it cannot trust, since
// that decides which rows are read; see refuseAltered.
const (
	chainFirst  = "first"
	chainLinked = "linked"
	chainBreak  = "break"
)

// Break reasons.
const (
	breakNoLocalHistory = "no_local_history"             // the destination was loaded before; this state directory has no earlier run
	breakCheckpoint     = "checkpoint_unusable"          // `latest` is missing or damaged beside runs that succeeded
	breakMissing        = "previous_manifest_missing"    // the previous run extracted and its manifest cannot be read
	breakAltered        = "previous_manifest_altered"    // it is not the manifest that run wrote
	breakUnverifiable   = "previous_manifest_unverified" // it carries no self hash and its run recorded no digest
)

// chainRecord is the link as run.json records it.
type chainRecord struct {
	Status             string `json:"status"` // first | linked | break
	Reason             string `json:"reason,omitempty"`
	Detail             string `json:"detail,omitempty"`
	PrevRun            string `json:"prev_run,omitempty"` // the run directory's name
	PrevManifestSHA256 string `json:"prev_manifest_sha256,omitempty"`
	// ExpectedSHA256 is the digest the previous run recorded for its
	// manifest, and FoundSHA256 that of the file there now, on a break.
	ExpectedSHA256 string `json:"expected_sha256,omitempty"`
	FoundSHA256    string `json:"found_sha256,omitempty"`

	prevPath string
}

// chainFrom decides the link for a run about to extract. replayedRunDir is the
// run whose owed batch this run has just delivered, if any; resumes says the
// read continues from a watermark the destination holds.
func chainFrom(contractStateDir, replayedRunDir string, resumes bool) chainRecord {
	path := ""
	if replayedRunDir != "" {
		path = filepath.Join(replayedRunDir, "extract.manifest.json")
	} else {
		var err error
		var lost *lostManifestError
		path, err = previousExtractManifest(contractStateDir)
		switch {
		case errors.Is(err, errNoPreviousRun) && !resumes:
			return chainRecord{Status: chainFirst}
		case errors.Is(err, errNoPreviousRun):
			return chainRecord{Status: chainBreak, Reason: breakNoLocalHistory,
				Detail: "the destination records an earlier load and this state directory has no earlier run"}
		case errors.As(err, &lost):
			return chainRecord{Status: chainBreak, Reason: breakMissing, Detail: err.Error(),
				PrevRun: filepath.Base(lost.runDir), ExpectedSHA256: recordedManifestSHA(lost.runDir)}
		case err != nil:
			return chainRecord{Status: chainBreak, Reason: breakCheckpoint, Detail: err.Error()}
		}
	}

	link := chainRecord{PrevRun: filepath.Base(filepath.Dir(path)), prevPath: path}
	got, err := checkManifest(path)
	if err == nil {
		link.Status, link.PrevManifestSHA256 = chainLinked, got.found
		return link
	}
	link.Status, link.Reason, link.Detail = chainBreak, breakMissing, err.Error()
	link.ExpectedSHA256, link.FoundSHA256 = got.recorded, got.found
	var altered *alteredManifestError
	switch {
	case errors.As(err, &altered):
		link.Reason = breakAltered
	case errors.Is(err, errUnverifiable):
		link.Reason = breakUnverifiable
	}
	return link
}

// argv states the link to artio-extract, which writes it into the manifest.
// The digest goes with the path, so the file linked to is the file checked.
func (l chainRecord) argv() []string {
	wire := struct {
		Status         string `json:"status"`
		Reason         string `json:"reason,omitempty"`
		PrevRun        string `json:"prev_run,omitempty"`
		ExpectedSHA256 string `json:"expected_sha256,omitempty"`
		FoundSHA256    string `json:"found_sha256,omitempty"`
	}{l.Status, l.Reason, l.PrevRun, l.ExpectedSHA256, l.FoundSHA256}
	if l.Status == chainLinked {
		wire.ExpectedSHA256 = l.PrevManifestSHA256
	}
	raw, _ := json.Marshal(wire) // strings only: cannot fail
	argv := []string{"-run-chain", string(raw)}
	if l.Status == chainLinked {
		argv = append(argv, "-prev-manifest", l.prevPath)
	}
	return argv
}

// resumesFromDestination reports whether an extract's argv continues from a
// watermark the destination answered with (sinceArgs).
func resumesFromDestination(argv []string) bool {
	return slices.Contains(argv, "-since-watermark-value")
}

// alteredManifestError is an extract manifest that is not the one its run
// wrote.
type alteredManifestError struct{ detail string }

func (e *alteredManifestError) Error() string { return e.detail }

var errUnverifiable = errors.New("it carries no self hash and its run recorded no digest for it")

type manifestDigests struct{ recorded, found string }

// checkManifest reports whether an earlier run's extract manifest is the one
// that run wrote: by the digest its run.json recorded when the extract step
// finished, and by the manifest's own hash over its bytes.
func checkManifest(path string) (manifestDigests, error) {
	d := manifestDigests{recorded: recordedManifestSHA(filepath.Dir(path))}
	raw, err := os.ReadFile(path) // #nosec G304 -- path is <contract state>/runs/<ts>/extract.manifest.json, from previousExtractManifest or the run unfinishedBatch listed
	if err != nil {
		return d, fmt.Errorf("previous extract manifest cannot be read: %w", err)
	}
	sum := sha256.Sum256(raw)
	d.found = "sha256:" + hex.EncodeToString(sum[:])
	if d.recorded != "" && d.recorded != d.found {
		return d, &alteredManifestError{fmt.Sprintf("previous extract manifest %s was altered: "+
			"its run recorded %s and it is %s", path, d.recorded, d.found)}
	}
	claimed, self := manifestSelfHash(raw)
	if claimed != "" && claimed != self {
		return d, &alteredManifestError{fmt.Sprintf("previous extract manifest %s was altered: "+
			"it does not match its own hash", path)}
	}
	if claimed == "" && d.recorded == "" {
		return d, fmt.Errorf("previous extract manifest %s: %w", path, errUnverifiable)
	}
	return d, nil
}

// refuseAltered is for the callers that act on what an earlier manifest says:
// where to read from, how many rows to expect. One shown to have been altered
// is not used; anything else about it is the caller's to judge.
func refuseAltered(path string) error {
	_, err := checkManifest(path)
	var altered *alteredManifestError
	if errors.As(err, &altered) {
		return err
	}
	return nil
}

// recordedManifestSHA is the digest a run recorded for its extract manifest;
// empty when it recorded none or its run.json cannot be read.
func recordedManifestSHA(runDir string) string {
	rm, err := readRunManifest(runDir)
	if err != nil {
		return ""
	}
	for _, s := range rm.Steps {
		if s.Name == "extract" {
			return s.ManifestSHA
		}
	}
	return ""
}

// manifestSelfHash is artio-extract's manifest.SelfHash: the document's bytes
// with the self hash emptied. Both are empty when the document claims none.
func manifestSelfHash(raw []byte) (claimed, recomputed string) {
	key := []byte(`"self_sha256": "`)
	doc := bytes.TrimSuffix(raw, []byte("\n"))
	at := bytes.LastIndex(doc, key)
	if at < 0 {
		return "", ""
	}
	start := at + len(key)
	n := bytes.IndexByte(doc[start:], '"')
	if n <= 0 {
		return "", ""
	}
	h := sha256.New()
	h.Write(doc[:start])
	h.Write(doc[start+n:])
	return string(doc[start : start+n]), "sha256:" + hex.EncodeToString(h.Sum(nil))
}
