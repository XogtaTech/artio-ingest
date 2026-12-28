package runner

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
)

// The record itself is runstate's, which a reverse run keeps too.
type RunState = runstate.RunState

const (
	DataNotCommitted    = runstate.DataNotCommitted
	DataIncomplete      = runstate.DataIncomplete
	DataCommitted       = runstate.DataCommitted
	DataNothingToCommit = runstate.DataNothingToCommit

	CheckpointNotApplicable = runstate.CheckpointNotApplicable
	CheckpointPending       = runstate.CheckpointPending
	CheckpointPublished     = runstate.CheckpointPublished

	EvidenceNotRequested = runstate.EvidenceNotRequested
	EvidencePending      = runstate.EvidencePending
	EvidenceDelivered    = runstate.EvidenceDelivered
	EvidenceFailed       = runstate.EvidenceFailed
)

// saveRunState and inDoubt are how a run writes its record; replaceable so a
// test can end the process right before or after any of them.
var (
	saveRunState = runstate.Save
	inDoubt      = runstate.InDoubt
)

// LoadRunState reads a run's state.
func LoadRunState(runDir string) (RunState, error) { return runstate.Load(runDir) }

// CommittedError is a run whose data committed and that has something left
// to do. The rows must not be sent again; what remains is named, and each
// part can be finished without them.
type CommittedError struct {
	State RunState
}

func (e *CommittedError) Error() string {
	return fmt.Sprintf("run %s committed its data; pending: %s. %s",
		e.State.RunID, strings.Join(e.State.Pending(), ", "), e.State.Guidance)
}

// ── the checkpoint ────────────────────────────────────────────────────────

// symlink is os.Symlink, replaceable so a test can stand in for a filesystem
// without symbolic links.
var symlink = os.Symlink

// publishCheckpoint is how a run moves `latest`; replaceable so a test can
// make the state directory refuse the write after the data has committed.
var publishCheckpoint = publishLatest

// publishLatest points <contract state>/latest at target (runs/<ts>) in one
// step, and reports whether it did.
//
// A symlink where the filesystem has them: created beside the pointer and
// renamed over it. Where it does not, a regular file holding the target,
// written and renamed the same way. Either is read back before success is
// reported, because a pointer that silently did not move is how the next run
// came to read a window again.
func publishLatest(contractStateDir, target string) error {
	link := filepath.Join(contractStateDir, "latest")
	// Named for the run: two runs of one contract that finish together must
	// not take each other's.
	tmp := fmt.Sprintf("%s.tmp-%s-%d", link, filepath.Base(target), os.Getpid())
	before, _ := readLatest(contractStateDir)
	if err := os.Remove(tmp); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("publish checkpoint: %w", err)
	}
	if linkErr := symlink(target, tmp); linkErr == nil {
		if err := os.Rename(tmp, link); err != nil {
			_ = os.Remove(tmp)
			return fmt.Errorf("publish checkpoint: %w", err)
		}
		runstate.SyncDir(contractStateDir)
	} else if err := runstate.WriteFileAtomic(link, []byte(target+"\n"), 0o600); err != nil {
		return fmt.Errorf("publish checkpoint (no symlink: %v): %w", linkErr, err)
	}
	got, err := readLatest(contractStateDir)
	if err != nil {
		return fmt.Errorf("publish checkpoint: reading it back: %w", err)
	}
	// Another value than the one it had is another run that finished at the
	// same moment and published after this one, which is not a failure to.
	if got != filepath.Clean(target) && got == before {
		return fmt.Errorf("publish checkpoint: latest names %q after writing %q", got, target)
	}
	return nil
}

// errNoLatest is a contract state directory with no `latest` at all.
var errNoLatest = errors.New("no latest checkpoint")

// readLatest is the run directory `latest` names, relative to the contract's
// state directory (runs/<ts>). It distinguishes a pointer that does not exist
// (errNoLatest) from one that cannot be read or makes no sense, which is an
// error and is never taken for a first run.
//
// Asked again before it is called unreadable: macOS can answer a readlink
// with EINVAL while another run's rename replaces the link.
func readLatest(contractStateDir string) (target string, err error) {
	for range 3 {
		if target, err = readLatestOnce(contractStateDir); err == nil || errors.Is(err, errNoLatest) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	return target, err
}

func readLatestOnce(contractStateDir string) (string, error) {
	link := filepath.Join(contractStateDir, "latest")
	info, err := os.Lstat(link)
	if errors.Is(err, fs.ErrNotExist) {
		return "", errNoLatest
	}
	if err != nil {
		return "", fmt.Errorf("checkpoint %s cannot be read: %w", link, err)
	}
	var target string
	if info.Mode()&fs.ModeSymlink != 0 {
		if target, err = os.Readlink(link); err != nil {
			return "", fmt.Errorf("checkpoint %s cannot be read: %w", link, err)
		}
	} else {
		b, err := os.ReadFile(link) // #nosec G304 -- link is <contract state>/latest, a plain-file pointer where symlinks are unavailable; its content is checked below to name runs/<ts>
		if err != nil {
			return "", fmt.Errorf("checkpoint %s cannot be read: %w", link, err)
		}
		target = strings.TrimSpace(string(b))
	}
	clean := filepath.Clean(target)
	if target == "" || filepath.IsAbs(clean) || filepath.Dir(clean) != "runs" || filepath.Base(clean) == "runs" {
		return "", fmt.Errorf("checkpoint %s is damaged: it names %q, not a run under runs/", link, target)
	}
	return clean, nil
}

// errNoPreviousRun is a verified first run: no `latest`, and no run directory
// that recorded a success. Nothing else is.
var errNoPreviousRun = errors.New("no previous run")

// lostManifestError is an earlier run that is known by name and whose extract
// manifest cannot be had. It is what the text says it is; the type is for the
// chain, which records which run it could not link to.
type lostManifestError struct {
	runDir string
	err    error
}

func (e *lostManifestError) Error() string { return e.err.Error() }
func (e *lostManifestError) Unwrap() error { return e.err }

// previousExtractManifest is the extract manifest of the run this one
// continues from.
//
// Only a verified first run answers errNoPreviousRun, and an unbounded read is
// only ever started on that answer. A pointer that cannot be read, that names
// something that is not a run, or that names a run whose manifest has gone, is
// an error: the history exists and cannot be consulted, which is not the same
// fact as there being none. A missing pointer beside runs that recorded
// success is an error for the same reason.
//
// A run that succeeded without extracting — a landing pattern on a day nothing
// landed — has no manifest of its own; the run before it is the one continued
// from, found by the same rules.
func previousExtractManifest(contractStateDir string) (string, error) {
	target, err := readLatest(contractStateDir)
	if errors.Is(err, errNoLatest) {
		ok, err := noSucceededRun(contractStateDir, "")
		if err != nil {
			return "", err
		}
		if !ok {
			return "", fmt.Errorf("checkpoint %s is missing, but earlier runs of this contract "+
				"recorded success; restore it (it names runs/<run>) rather than reading "+
				"from the beginning", filepath.Join(contractStateDir, "latest"))
		}
		return "", errNoPreviousRun
	}
	if err != nil {
		return "", err
	}
	runDir := filepath.Join(contractStateDir, target)
	if _, err := os.Stat(runDir); err != nil {
		return "", &lostManifestError{runDir, fmt.Errorf("checkpoint names %s, which cannot be opened: %w", runDir, err)}
	}
	p := filepath.Join(runDir, "extract.manifest.json")
	if _, err := os.Stat(p); err == nil {
		return p, nil
	} else if !errors.Is(err, fs.ErrNotExist) {
		return "", &lostManifestError{runDir, fmt.Errorf("previous extract manifest %s cannot be read: %w", p, err)}
	}
	// No manifest. Only a run that says it extracted nothing may lack one.
	rm, err := readRunManifest(runDir)
	if err != nil {
		return "", &lostManifestError{runDir, fmt.Errorf("checkpoint names %s, which has neither an extract manifest nor a "+
			"readable run manifest: %w", runDir, err)}
	}
	if hasStep(rm, "extract") {
		return "", &lostManifestError{runDir, fmt.Errorf("checkpoint names %s, whose run extracted, but its extract manifest "+
			"is missing", runDir)}
	}
	return earlierExtractManifest(contractStateDir, filepath.Base(target))
}

// earlierExtractManifest walks back from before the run named, past runs that
// extracted nothing, to the newest successful run that did.
func earlierExtractManifest(contractStateDir, before string) (string, error) {
	names, err := runNames(contractStateDir)
	if err != nil {
		return "", err
	}
	for i := len(names) - 1; i >= 0; i-- {
		if names[i] >= before {
			continue
		}
		runDir := filepath.Join(contractStateDir, "runs", names[i])
		rm, err := readRunManifest(runDir)
		if errors.Is(err, fs.ErrNotExist) {
			continue // a run that never wrote its manifest did not succeed
		}
		if err != nil {
			return "", fmt.Errorf("run %s cannot be read: %w", runDir, err)
		}
		if rm.Outcome != "succeeded" {
			continue
		}
		if !hasStep(rm, "extract") {
			continue
		}
		p := filepath.Join(runDir, "extract.manifest.json")
		if _, err := os.Stat(p); err != nil {
			return "", &lostManifestError{runDir, fmt.Errorf("run %s extracted, but its extract manifest cannot be read: %w", runDir, err)}
		}
		return p, nil
	}
	return "", errNoPreviousRun
}

// noSucceededRun reports whether no run directory of the contract, other than
// skip, recorded a success. Any run manifest it cannot read is an error: a
// first run is only a first run when that can be shown.
func noSucceededRun(contractStateDir, skip string) (bool, error) {
	names, err := runNames(contractStateDir)
	if err != nil {
		return false, err
	}
	for _, n := range names {
		if n == skip {
			continue
		}
		rm, err := readRunManifest(filepath.Join(contractStateDir, "runs", n))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return false, fmt.Errorf("cannot tell whether this is a first run: %w", err)
		}
		if rm.Outcome == "succeeded" {
			return false, nil
		}
	}
	return true, nil
}

// runNames lists the contract's run directories, oldest first. No runs
// directory is no runs.
func runNames(contractStateDir string) ([]string, error) {
	entries, err := os.ReadDir(filepath.Join(contractStateDir, "runs"))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("run history %s cannot be read: %w", filepath.Join(contractStateDir, "runs"), err)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		if e.IsDir() {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	return names, nil
}

func readRunManifest(runDir string) (*runManifest, error) {
	data, err := os.ReadFile(filepath.Join(runDir, "run.json")) // #nosec G304 -- runDir is a run directory under -state, or the one findRunDir accepted because it holds run.json; fixed file name run.json
	if err != nil {
		return nil, err
	}
	var rm runManifest
	if err := json.Unmarshal(data, &rm); err != nil {
		return nil, fmt.Errorf("%s is damaged: %w", filepath.Join(runDir, "run.json"), err)
	}
	return &rm, nil
}

func hasStep(rm *runManifest, name string) bool {
	for _, s := range rm.Steps {
		if s.Name == name {
			return true
		}
	}
	return false
}

// settlePendingCheckpoints records the checkpoint of any run that committed
// its data and could not record it, before this run reads anything.
//
// Such a run is newer than `latest`. Left alone, the next run would continue
// from the run before it — re-reading a window a destination already holds —
// and a landing pattern would hand it the same file again. Its run directory
// says what it committed, so finishing its checkpoint is a matter of writing
// what it could not: the ledger entry and the pointer. Done here, the run that
// repairs it continues from the expected batch.
func settlePendingCheckpoints(stateRoot, name, currentRun string) error {
	contractStateDir := filepath.Join(stateRoot, name)
	names, err := runNames(contractStateDir)
	if err != nil {
		return err
	}
	// A pointer that cannot be read does not stop this by itself — whatever
	// reads the checkpoint later refuses on its own terms — but it does stop
	// a pending checkpoint being recorded over it, because which run is newer
	// can then not be told.
	newestDone := ""
	target, latestErr := readLatest(contractStateDir)
	if latestErr == nil {
		newestDone = filepath.Base(target)
	} else if errors.Is(latestErr, errNoLatest) {
		latestErr = nil
	}
	for i := len(names) - 1; i >= 0; i-- {
		n := names[i]
		if n == currentRun {
			continue
		}
		if n <= newestDone {
			return nil
		}
		runDir := filepath.Join(contractStateDir, "runs", n)
		st, err := LoadRunState(runDir)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return fmt.Errorf("run %s left a state that cannot be read: %w", runDir, err)
		}
		if (st.Data != DataCommitted && st.Data != DataNothingToCommit) || st.Checkpoint != CheckpointPending {
			continue
		}
		// Found: the newest run that committed and did not move the pointer.
		if latestErr != nil {
			return fmt.Errorf("run %s committed its data and its checkpoint is pending, and the "+
				"current checkpoint cannot be read to put it after: %w", runDir, latestErr)
		}
		rm, err := readRunManifest(runDir)
		if err != nil {
			return fmt.Errorf("run %s committed its data and its checkpoint is pending, but its "+
				"run manifest cannot be read to finish it: %w", runDir, err)
		}
		if rm.SourcePattern != "" && rm.SourceFile != "" {
			l, err := readLedger(stateRoot, name)
			if err != nil {
				return err
			}
			if !l.recordsRun(rm.NativeRunID) {
				if err := recordLanded(stateRoot, name, rm.SourceFile, rm.NativeRunID); err != nil {
					return fmt.Errorf("finish the checkpoint of run %s: record landed file: %w", rm.NativeRunID, err)
				}
			}
		}
		if err := publishCheckpoint(contractStateDir, filepath.Join("runs", n)); err != nil {
			return fmt.Errorf("finish the checkpoint of run %s: %w", rm.NativeRunID, err)
		}
		st.Checkpoint, st.CheckpointError = CheckpointPublished, ""
		if err := saveRunState(runDir, &st); err != nil {
			return fmt.Errorf("finish the checkpoint of run %s: %w", rm.NativeRunID, err)
		}
		fmt.Fprintf(os.Stderr, "artio-run: recorded the pending checkpoint of run %s (%s) before continuing\n",
			rm.NativeRunID, runDir)
		return nil
	}
	return nil
}
