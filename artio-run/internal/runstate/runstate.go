// Package runstate is the record of what a run did with its rows, which both
// kinds of run keep: run-state.json in the run's directory.
package runstate

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
)

// A run does three things that can each succeed or fail on their own, and a
// caller has to be told which:
//
//	data        the rows reached the destination (or did not, or partly)
//	checkpoint  the local record of where the contract has got to — the
//	            landing ledger and the `latest` pointer — moved past them
//	evidence    the Orchestra evidence bundle was written where it was asked for
//
// One outcome string cannot carry that. A run whose rows committed and whose
// evidence directory was unavailable used to return an error while its
// manifest said "succeeded" and its metrics said 1, and the natural reaction
// to an error — run it again — sends the rows a second time. The state below
// is persisted beside the run manifest under the run's id, updated as each
// part settles, and is what the exit code, the metrics and `artio-run
// evidence retry` all read.

// Data states.
const (
	DataNotCommitted    = "not_committed"     // no destination was asked to commit; files may lie there that no table names
	DataIncomplete      = "incomplete"        // whoever reads a destination may see rows: delivery began, or was about to
	DataCommitted       = "committed"         // every destination committed the batch
	DataNothingToCommit = "nothing_to_commit" // nothing had landed; nothing was sent
)

// Checkpoint states.
const (
	CheckpointNotApplicable = "not_applicable" // the run committed nothing to advance past
	CheckpointPending       = "pending"        // data committed; the checkpoint is not yet recorded
	CheckpointPublished     = "published"
)

// Evidence states.
const (
	EvidenceNotRequested = "not_requested" // the run had no Orchestra context
	EvidencePending      = "pending"
	EvidenceDelivered    = "delivered"
	EvidenceFailed       = "failed"
)

// KindReverse is the kind of a reverse run's record.
const KindReverse = "reverse"

// File is the run's live state, beside run.json.
const File = "run-state.json"

// RunState is what a run did, part by part, as last recorded.
type RunState struct {
	RunID string `json:"run_id"`
	// CorrelationID, AttemptID and ScheduleInstanceID are the Artio
	// Orchestra dispatch attempt that started this run, copied from its
	// execution context, so Orchestra matches the file to the attempt
	// directly. Absent when the run is not Orchestra's.
	CorrelationID      string `json:"correlation_id,omitempty"`
	AttemptID          string `json:"attempt_id,omitempty"`
	ScheduleInstanceID string `json:"schedule_instance_id,omitempty"`
	Contract           string `json:"contract"`
	// Kind is KindReverse for a run out of the lake, and absent for one into it.
	Kind   string `json:"kind,omitempty"`
	RunDir string `json:"run_dir"`

	Data string `json:"data"`
	// FilesMayLieIn names what may hold files of this run that the run cannot
	// take back: a mirror that no catalog of the contract reads, whose readers
	// see the files themselves, or a sealed export's unfinished file.
	FilesMayLieIn []string `json:"files_may_lie_in,omitempty"`

	Checkpoint      string `json:"checkpoint"`
	CheckpointError string `json:"checkpoint_error,omitempty"`

	Evidence         string `json:"evidence"`
	EvidencePath     string `json:"evidence_path,omitempty"`
	EvidenceError    string `json:"evidence_error,omitempty"`
	EvidenceAttempts int    `json:"evidence_attempts,omitempty"`

	// ArchiveError is the source file's move to the contract's archive, when
	// it failed after everything else had settled. `artio-run archive` does
	// it again.
	ArchiveError string `json:"archive_error,omitempty"`

	// RowsMustNotBeResent is the one question a caller acting on a failure
	// has to answer, answered: some or all destinations hold this run's rows,
	// so running the window again by hand duplicates them.
	RowsMustNotBeResent bool `json:"rows_must_not_be_resent"`
	// Guidance is what an operator should do next, in words.
	Guidance  string `json:"guidance,omitempty"`
	UpdatedAt string `json:"updated_at"`
}

// Complete reports whether nothing is left to do for this run.
func (s RunState) Complete() bool {
	return (s.Data == DataCommitted || s.Data == DataNothingToCommit) &&
		(s.Checkpoint == CheckpointPublished || s.Checkpoint == CheckpointNotApplicable) &&
		(s.Evidence == EvidenceDelivered || s.Evidence == EvidenceNotRequested) &&
		s.ArchiveError == ""
}

// Pending names what is outstanding after the data committed.
func (s RunState) Pending() []string {
	var out []string
	if s.Checkpoint == CheckpointPending {
		out = append(out, "checkpoint")
	}
	if s.Evidence == EvidencePending || s.Evidence == EvidenceFailed {
		out = append(out, "evidence")
	}
	if s.ArchiveError != "" {
		out = append(out, "archive")
	}
	return out
}

// Settle fills in the derived fields from the states.
func (s *RunState) Settle() {
	s.RowsMustNotBeResent = s.Data == DataCommitted || s.Data == DataIncomplete
	s.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	var g []string
	switch s.Data {
	case DataCommitted:
		g = append(g, "The rows of this run are in the destination. Do not run this window again "+
			"or resend its rows.")
	case DataIncomplete:
		if s.Kind == KindReverse {
			// Nothing guards a delivery out of the lake against a second one.
			g = append(g, "The destination may hold rows of this run. Look there before you run it again.")
			break
		}
		if len(s.FilesMayLieIn) > 0 {
			// No loader was asked yet, so there is no batch to offer again.
			g = append(g, "No table names this run's rows. "+strings.Join(s.FilesMayLieIn, ", ")+" may hold files of it, and "+
				"no catalog of the contract says which files there count: look there before you run it again.")
			break
		}
		g = append(g, "Some destinations may hold this run's batch. Do not resend its rows by hand: "+
			"the next incremental run re-offers the same batch to every destination, and the "+
			"replay guard admits it once.")
	case DataNotCommitted:
		g = append(g, "No destination was asked to commit this run's rows; running it again is safe. "+
			"Files of it that no table names may lie at the landed prefix or a mirror.")
		if s.Kind == KindReverse {
			g = []string{"Nothing was delivered; running it again is safe."}
		}
	}
	if s.Kind == KindReverse && len(s.FilesMayLieIn) > 0 {
		g = append(g, "The unfinished file "+strings.Join(s.FilesMayLieIn, ", ")+" could not be removed: remove it.")
	}
	if s.Checkpoint == CheckpointPending {
		g = append(g, "The checkpoint was not recorded ("+s.CheckpointError+"). Make the state "+
			"directory writable; the next run of this contract records it before reading anything.")
	}
	if s.Evidence == EvidenceFailed || (s.Evidence == EvidencePending && (s.EvidenceAttempts > 0 || s.Data == DataCommitted || s.Data == DataNothingToCommit)) {
		g = append(g, "Evidence was not delivered. Deliver it alone, without moving data: "+
			"artio-run evidence retry "+s.RunDir+" -contract <contract.yaml>")
	}
	if s.ArchiveError != "" {
		g = append(g, "The source file was not archived ("+s.ArchiveError+"); "+
			"artio-run archive <contract.yaml> -to <dir> moves it.")
	}
	s.Guidance = strings.Join(g, " ")
}

// Save writes the state atomically: a reader sees the old record or
// the new one, never half of either.
func Save(runDir string, s *RunState) error {
	s.Settle()
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return WriteFileAtomic(filepath.Join(runDir, File), append(data, '\n'), 0o600)
}

// NewRunDir makes the directory of a run that starts now, under dir, and
// returns the time it is named for. No two runs ever share one: a run that
// finds the name taken takes a later time.
func NewRunDir(dir string, now func() time.Time) (time.Time, string, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return time.Time{}, "", err
	}
	for try := 0; ; try++ {
		at := now().UTC()
		runDir := filepath.Join(dir, at.Format("20060102T150405.000000000Z"))
		err := os.Mkdir(runDir, 0o700)
		if err == nil {
			return at, runDir, nil
		}
		if !errors.Is(err, fs.ErrExist) || try == 100 {
			return time.Time{}, "", err
		}
		time.Sleep(time.Millisecond)
	}
}

// InDoubt says on the disk that a reader of a destination may see rows of this
// run. It comes before the first step that can make any visible, so that a run that
// is killed from there on, or a machine that loses its power, leaves a record
// that says so; and it is synced, the directory too, before it returns. What
// the run itself knows stays in s: a run that lives on writes what it knows.
//
// A caller that gets an error must not go on: the disk would still say that
// nothing was sent.
func InDoubt(runDir string, s RunState) error {
	s.Data = DataIncomplete
	if err := Save(runDir, &s); err != nil {
		return fmt.Errorf("nothing was sent, because the run's state cannot be recorded first: %w", err)
	}
	d, err := os.Open(runDir) // #nosec G304 -- the run's own directory under -state
	if err == nil {
		err = d.Sync()
		d.Close()
	}
	// Some systems and file systems have no such thing as syncing a directory:
	// Windows, those that say EINVAL, and those that sync nothing opened for
	// reading alone, which say EBADF.
	if err != nil && runtime.GOOS != "windows" && !errors.Is(err, errors.ErrUnsupported) &&
		!errors.Is(err, syscall.EINVAL) && !errors.Is(err, syscall.EBADF) {
		return fmt.Errorf("nothing was sent, because the run's state is not certain to be on the disk: %w", err)
	}
	return nil
}

// Load reads a run's state.
func Load(runDir string) (RunState, error) {
	var s RunState
	data, err := os.ReadFile(filepath.Join(runDir, File)) // #nosec G304 -- runDir is a run directory under -state, or the one findRunDir accepted because it holds run.json; fixed file name run-state.json
	if err != nil {
		return s, err
	}
	if err := json.Unmarshal(data, &s); err != nil {
		return s, fmt.Errorf("%s: %w", filepath.Join(runDir, File), err)
	}
	return s, nil
}

// WriteFileAtomic writes to a temporary file in the same directory, syncs it,
// renames it over path and syncs the directory, and reports every error.
func WriteFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		f.Close()
		return err
	}
	if err := f.Chmod(mode); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	ok = true
	SyncDir(dir)
	return nil
}

// SyncDir makes a rename durable where the platform allows it. Not every
// filesystem supports syncing a directory, and the rename has already
// happened, so a failure here is not reported.
func SyncDir(dir string) {
	if d, err := os.Open(dir); err == nil { // #nosec G304 -- dir is the parent of a run-state.json or latest pointer writeFileAtomic just renamed into place under -state; opened only to fsync it
		_ = d.Sync()
		d.Close()
	}
}

// OrchestraIDs copies the attempt's identity from the Artio Orchestra
// execution context (-artio-orchestra-context): correlation_id and
// attempt_id together name one dispatch attempt. A standalone run has no
// context and records none of them.
func (s *RunState) OrchestraIDs(correlationID, attemptID, scheduleInstanceID string) {
	s.CorrelationID = strings.TrimSpace(correlationID)
	s.AttemptID = strings.TrimSpace(attemptID)
	s.ScheduleInstanceID = strings.TrimSpace(scheduleInstanceID)
}
