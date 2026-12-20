package runner

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"path/filepath"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

// RetryOptions says which run's evidence to deliver again, and where.
type RetryOptions struct {
	// Run is a run directory, or a run id looked up under StateDir.
	Run      string
	StateDir string
	// ContractPath is the contract the run executed. It must be the same
	// file: its digest is checked against the one run.json recorded, because
	// the bundle describes the contract's lineage and a changed contract
	// would describe a run that did not happen.
	ContractPath string
	// Load loads the contract for the environment the run recorded.
	Load func(environment string) (*contract.Contract, error)
	// Orchestra overrides the context run.json recorded. Nil uses that one.
	Orchestra *governance.Context
	// EvidenceOut overrides where the run was asked to write the bundle.
	EvidenceOut string
	// MetricsPush is a Pushgateway to push the run's refreshed metrics to.
	MetricsPush string
	Log         *slog.Logger
}

// RetryEvidence writes a run's evidence bundle again, and nothing else.
//
// No step runs and no destination is asked anything: the bundle is built from
// the run's own record — run.json, the step manifests it names, and the run
// state — which is everything the run would have written had the evidence
// directory been there. The run state and the run's metrics are then brought
// up to date, so every reader agrees the run is finished.
func RetryEvidence(o RetryOptions) (RunState, error) {
	if o.Log == nil {
		o.Log = slog.Default()
	}
	runDir, err := findRunDir(o.StateDir, o.Run)
	if err != nil {
		return RunState{}, err
	}
	rm, err := readRunManifest(runDir)
	if err != nil {
		return RunState{}, fmt.Errorf("run %s: %w", runDir, err)
	}
	st, err := LoadRunState(runDir)
	if err != nil {
		return RunState{}, fmt.Errorf("run %s has no readable run state: %w", runDir, err)
	}
	if st.Evidence == EvidenceDelivered && o.EvidenceOut == "" {
		return st, nil
	}
	if o.ContractPath == "" || o.Load == nil {
		return st, errors.New("evidence retry needs the contract the run executed (-contract)")
	}
	sum, err := fileSHA256(o.ContractPath)
	if err != nil {
		return st, fmt.Errorf("hash contract: %w", err)
	}
	if sum != rm.ContractSHA256 {
		return st, fmt.Errorf("%s is not the contract run %s executed (%s, the run recorded %s); "+
			"evidence describes the contract a run used, so it is not rebuilt from another",
			o.ContractPath, rm.NativeRunID, sum, rm.ContractSHA256)
	}
	c, err := o.Load(rm.Environment)
	if err != nil {
		return st, err
	}
	ctx := o.Orchestra
	if ctx == nil {
		ctx = rm.Orchestra
	}
	if ctx == nil {
		return st, fmt.Errorf("run %s was not asked for Artio Orchestra evidence and none was given "+
			"(-artio-orchestra-context)", rm.NativeRunID)
	}
	path := o.EvidenceOut
	if path == "" {
		path = st.EvidencePath
	}
	if path == "" {
		path = filepath.Join(runDir, "artio-orchestra-evidence.json")
	}

	// The bundle carries the delivery state as it is now, which may be
	// further on than when run.json was sealed: a checkpoint recorded since.
	// run.json itself is not rewritten; the bundle attests to it as it is.
	sealed := *rm
	current := st
	sealed.Delivery = &current
	st.EvidenceAttempts++
	writeErr := writeGovernanceBundle(c, &sealed, Options{Orchestra: ctx, EvidenceOut: path}, runDir)
	if writeErr != nil {
		st.Evidence, st.EvidenceError = EvidenceFailed, writeErr.Error()
	} else {
		st.Evidence, st.EvidenceError, st.EvidencePath = EvidenceDelivered, "", path
	}
	if err := saveRunState(runDir, &st); err != nil {
		if writeErr != nil {
			return st, fmt.Errorf("write Artio Orchestra evidence: %v; run state not recorded: %w", writeErr, err)
		}
		return st, fmt.Errorf("evidence written to %s; run state not recorded: %w", path, err)
	}

	reg := metrics.NewRegistry()
	if err := newRunGauges(reg).recordDurable(runDir); err != nil {
		o.Log.Warn("run metrics not refreshed", "error", err)
	} else {
		publish(o.Log, reg, runDir, o.MetricsPush, rm.Contract)
	}
	if writeErr != nil {
		return st, fmt.Errorf("write Artio Orchestra evidence: %w", writeErr)
	}
	return st, nil
}

// findRunDir is the run directory a run reference names: a directory holding
// run.json, or a run id found under the state directory.
func findRunDir(stateDir, ref string) (string, error) {
	if ref == "" {
		return "", errors.New("name the run: its directory, or its run id")
	}
	if _, err := os.Stat(filepath.Join(ref, "run.json")); err == nil {
		return ref, nil
	}
	if stateDir == "" {
		stateDir = "state"
	}
	matches, err := filepath.Glob(filepath.Join(stateDir, "*", "runs", "*", "run.json"))
	if err != nil {
		return "", err
	}
	for _, m := range matches {
		data, err := os.ReadFile(m) // #nosec G304 -- m is a run.json matched by the glob <-state>/*/runs/*/run.json; read only to compare its native_run_id with the run asked for
		if err != nil {
			continue
		}
		var head struct {
			NativeRunID string `json:"native_run_id"`
		}
		if json.Unmarshal(data, &head) == nil && strings.EqualFold(head.NativeRunID, ref) {
			return filepath.Dir(m), nil
		}
	}
	if _, err := os.Stat(ref); err == nil {
		return "", fmt.Errorf("%s has no run.json: it is not a run directory", ref)
	} else if !errors.Is(err, fs.ErrNotExist) {
		return "", err
	}
	return "", fmt.Errorf("no run %s under %s", ref, stateDir)
}
