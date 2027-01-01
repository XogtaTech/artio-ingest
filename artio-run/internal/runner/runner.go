// Package runner turns a contract into tool invocations, chains their
// manifests, keeps filesystem state, checks drift and history-scoped DQ,
// and emits the run manifest — the chain-of-custody root for the run.
package runner

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
	"github.com/xogtatech/artio-ingest/artio-run/internal/reverse"
	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
	"github.com/xogtatech/artio-ingest/artio-secrets"
)

// Options for one run.
type Options struct {
	StateDir    string // default ./state
	BinDir      string // "" => PATH
	Incremental bool   // watermark continuation via latest run
	// SourceFile names the file a file-kind source reads on this run, in
	// place of the contract's path or pattern: a re-run of one day's feed.
	SourceFile string
	// BusinessDate is the day the data is for, YYYY-MM-DD, when the operator
	// or orchestrator said; a control file's business_date overrides it.
	BusinessDate string
	// MarkerPath is the control file that released this run, when one did.
	// The data file it names is the run's source; its digest and record
	// count are checked (see marker.go).
	MarkerPath  string
	Orchestra   *governance.Context
	EvidenceOut string

	// EventsOut streams evidence events as they happen, one JSON object per
	// line. The bundle is written once at the end, which is right for evidence
	// and useless for watching: a run that takes four minutes says nothing for
	// four minutes, and a run that dies says nothing at all. Empty means no
	// stream.
	EventsOut string

	// LineageURL is an OpenLineage collector (Marquez). Empty means events are
	// written beside the run manifest but not transmitted.
	LineageURL string

	// RunValues are the substitutions for ${...} in added-column values.
	// Populated by Run before any step is built.
	RunValues contract.RunValues

	// Log receives the run's structured log lines. Nil means slog.Default.
	Log *slog.Logger

	// Tracer starts one span for the run and one per step, and hands the
	// trace to each child tool through TRACEPARENT. Nil is a no-op.
	Tracer *trace.Provider

	// Metrics receives the run's gauges; nil means metrics.Default. They
	// are always written to <run dir>/metrics.prom.
	Metrics *metrics.Registry

	// MetricsPush is a Pushgateway base URL. Empty means no push.
	MetricsPush string

	// Secrets resolves the contract's credential references. Nil means the
	// resolver built from the environment.
	Secrets *secrets.Resolver
}

// stepRecord is one executed step in the run manifest.
type stepRecord struct {
	Name         string   `json:"name"`
	Argv         []string `json:"argv"` // secrets never appear (env-passed)
	ManifestPath string   `json:"manifest_path,omitempty"`
	ManifestSHA  string   `json:"manifest_sha256,omitempty"`
	ExitCode     int      `json:"exit_code"`
	StartedAt    string   `json:"started_at"`
	CompletedAt  string   `json:"completed_at"`
	// Seconds is the step's wall time. Recorded so the run's metrics can be
	// derived from what was persisted rather than from the process's memory.
	Seconds float64 `json:"seconds"`
}

// runManifest is the chain-of-custody root document for one run.
type runManifest struct {
	Tool string `json:"tool"`

	// Proxy is the outbound HTTP(S) proxy this run used (HTTPS_PROXY), with
	// any credentials replaced by REDACTED; null when it connected directly.
	// Through a proxy the address actually connected to is the proxy's
	// choice, so the record says one was there.
	Proxy *string `json:"proxy"`

	// Telemetry is every telemetry destination the run was configured with
	// (OpenLineage collector, Pushgateway, OTLP collector): its origin and
	// whether it was reached over TLS or in plaintext. They are the
	// customer's; plain http is allowed and recorded here.
	Telemetry []telemetryRecord `json:"telemetry"`

	NativeRunID      string `json:"native_run_id"`
	OpenLineageRunID string `json:"openlineage_run_id"`
	Contract         string `json:"contract"`
	ContractSHA256   string `json:"contract_sha256"`
	Flow             string `json:"flow"`
	// SourceFile is the file a file-kind source read on this run; SourcePattern
	// the landing pattern it was chosen from, when the contract names one.
	SourceFile    string `json:"source_file,omitempty"`
	SourcePattern string `json:"source_pattern,omitempty"`
	// Marker is the control file that released the run and what it said;
	// Reconciliation is every check the run made against it, with what was
	// expected and what was found, whether or not the run went on.
	Marker         *Marker         `json:"marker,omitempty"`
	Reconciliation *Reconciliation `json:"reconciliation,omitempty"`
	// BusinessDate is the day the data is for: what ${run.business_date}
	// resolved to on this run, and where it came from.
	BusinessDate       string `json:"business_date,omitempty"`
	BusinessDateSource string `json:"business_date_source,omitempty"`
	// Note says why a run did less than usual: nothing landed, nothing past
	// the watermark.
	Note string `json:"note,omitempty"`
	// ArchivedTo is where the source file was moved at the end of the run,
	// when the contract names an archive.
	ArchivedTo string `json:"archived_to,omitempty"`

	// Environment is which paths this run used. A run that read somewhere
	// other than what the contract says on its face has to say so.
	Environment string `json:"environment,omitempty"`
	Fingerprint string `json:"contract_fingerprint"`
	// Chain is the link from this run's extract manifest to the one before
	// it, or why there is none. Absent when the run extracted nothing.
	Chain *chainRecord `json:"chain,omitempty"`
	Steps []stepRecord `json:"steps"`
	// InputRows is how many rows the batch held in a flow with no extract
	// step, as the manifest beside its files states and artio-load counted. The next run's row-count
	// comparison reads it. Absent when the run extracted: that count is in
	// the extract manifest.
	InputRows  *int        `json:"input_rows,omitempty"`
	DQ         []dqResult  `json:"dq,omitempty"`
	Protection *protection `json:"protection,omitempty"`
	// Egress is the destination policy this run was held to and who stated
	// it, so the evidence says not only what was written in the clear but
	// that the destination admitted it.
	Egress *contract.EgressDecision `json:"egress,omitempty"`
	// CatalogTLS names each catalog this run committed into without
	// verifying its certificate, as the catalog's own entry asked.
	CatalogTLS  []contract.CatalogTLS `json:"catalog_tls,omitempty"`
	Outcome     string                `json:"outcome"`
	StartedAt   string                `json:"started_at"`
	CompletedAt string                `json:"completed_at"`
	SelfSHA256  string                `json:"self_sha256"`
	Labels      map[string]string     `json:"labels,omitempty"`
	Orchestra   *governance.Context   `json:"artio-orchestra,omitempty"`

	// Delivery is the state of the run's data, checkpoint and evidence when
	// this manifest was sealed. The evidence is delivered after the manifest
	// it attests to, so here it is at most "pending"; run-state.json beside
	// this file is the record that moves on.
	Delivery *RunState `json:"delivery,omitempty"`
}

// DQ verdicts.
//
// pass and fail are comparisons that were made. not_applicable is a check
// with nothing to compare against on a verified first run. indeterminate is a
// comparison that could not be made — the baseline exists and cannot be read,
// or is zero — and is never reported as a pass: the contract's on_fail decides
// whether it stops the run. warn is a failed comparison the contract accepts.
const (
	VerdictPass          = "pass"
	VerdictWarn          = "warn"
	VerdictFail          = "fail"
	VerdictNotApplicable = "not_applicable"
	VerdictIndeterminate = "indeterminate"
)

type dqResult struct {
	Check   string `json:"check"`
	Verdict string `json:"verdict"` // pass | warn | fail | not_applicable | indeterminate
	Detail  string `json:"detail,omitempty"`
	// Reason says why a check was not a plain comparison: first_run,
	// no_recorded_count, zero_baseline, baseline_unreadable, baseline_damaged.
	Reason string `json:"reason,omitempty"`
	// OnFail is the contract's choice for a check that did not pass: what an
	// indeterminate result did to the run.
	OnFail string `json:"on_fail,omitempty"`
}

// protection is the compliance posture of one run.
//
// ui-integration-design.md §4.4 point 5 asks for downgraded-PCI columns to be
// flagged distinctly from chosen-FPE PII columns, on every run rather than once
// at authoring: "the compliance posture is a standing fact". The two are
// identical to a naive `mode: fpe` check and mean entirely different things to
// an assessor — one is a PII column pseudonymised on purpose, the other is a
// card column that is not descoped.
type protection struct {
	// Applied says whether anything transformed these values on this run, as
	// distinct from the contract declaring that something should. They are not
	// the same fact, and reporting the declaration as though it were the
	// outcome is how a catalog comes to advertise protection that was never
	// applied. tokstage sets this once it is wired into the extract; until
	// then every run says false, out loud.
	Applied         bool   `json:"applied"`
	Note            string `json:"note,omitempty"`
	ValuesTokenized int64  `json:"values_tokenized,omitempty"`

	VaultToken     []string           `json:"vault_token,omitempty"`
	FPE            []string           `json:"fpe,omitempty"`
	Encrypt        []string           `json:"encrypt,omitempty"`
	Pseudonymize   []string           `json:"pseudonymize,omitempty"`
	Mask           []string           `json:"mask,omitempty"`
	DowngradedPCI  []downgradedColumn `json:"downgraded_pci,omitempty"`
	InTheClear     []string           `json:"classified_unprotected,omitempty"`
	NotPCIDescoped bool               `json:"not_pci_descoped,omitempty"`
}

type downgradedColumn struct {
	Name           string `json:"name"`
	DowngradedFrom string `json:"downgraded_from"`
	Reason         string `json:"downgrade_reason"`
	AcknowledgedBy string `json:"acknowledged_by"`
	AcknowledgedAt string `json:"acknowledged_at"`
}

// summarizeProtection reads the contract, not the run: what a column was
// declared as is the fact being reported.
func summarizeProtection(c *contract.Contract) *protection {
	if c.Tokenization == nil || len(c.Tokenization.Columns) == 0 {
		return nil
	}
	p := &protection{}
	for _, col := range c.Tokenization.Columns {
		switch {
		case col.Mode == contract.ModeVaultToken:
			p.VaultToken = append(p.VaultToken, col.Name)
		case col.Mode == contract.ModeFPE && col.Class == "pci":
			p.DowngradedPCI = append(p.DowngradedPCI, downgradedColumn{
				Name:           col.Name,
				DowngradedFrom: string(col.DowngradedFrom),
				Reason:         col.DowngradeReason,
				AcknowledgedBy: col.AcknowledgedBy,
				AcknowledgedAt: col.AcknowledgedAt,
			})
			p.NotPCIDescoped = true
		case col.Mode == contract.ModeFPE:
			p.FPE = append(p.FPE, col.Name)
		case col.Mode == contract.ModeEncrypt:
			p.Encrypt = append(p.Encrypt, col.Name)
		case col.Mode == contract.ModePseudonymize:
			p.Pseudonymize = append(p.Pseudonymize, col.Name)
		case col.Mode == contract.ModeMask:
			p.Mask = append(p.Mask, col.Name)
		default:
			p.InTheClear = append(p.InTheClear, col.Name)
		}
	}
	sort.Strings(p.VaultToken)
	sort.Strings(p.FPE)
	sort.Strings(p.Encrypt)
	sort.Strings(p.Pseudonymize)
	sort.Strings(p.Mask)
	sort.Strings(p.InTheClear)
	if !p.Applied && (len(p.VaultToken) > 0 || len(p.FPE) > 0 || len(p.Encrypt) > 0 ||
		len(p.Pseudonymize) > 0 || len(p.Mask) > 0 || len(p.DowngradedPCI) > 0) {
		p.Note = "declared in the contract; no tokenization stage ran on this " +
			"run, so these values were written as they were read"
	}
	return p
}

// extractManifest is the subset of a artio-extract manifest the runner reads.
type extractManifest struct {
	Output struct {
		Path string `json:"path"`
		Rows int    `json:"rows"`
	} `json:"output"`
	Schema struct {
		Fields      []contract.Field `json:"fields"`
		Fingerprint string           `json:"fingerprint"`
	} `json:"schema"`
	Watermark *struct {
		Column string `json:"column"`
		Value  string `json:"value"`
	} `json:"watermark"`
	// DQ carries the column-scoped verdicts artio-extract reached over the
	// rows, so the run manifest records the whole picture in one place rather
	// than half here and half in a step's stdout.
	DQ []dqResult `json:"dq,omitempty"`
	// Tokenization is present when the stage actually ran. Its absence is what
	// makes the run manifest's `applied: false` true rather than assumed.
	Tokenization *struct {
		Mode            string   `json:"mode"`
		Columns         []string `json:"columns"`
		ValuesTokenized int64    `json:"values_tokenized"`
	} `json:"tokenization,omitempty"`
}

// Run executes a contract.
func Run(c *contract.Contract, contractPath string, opts Options) (err error) {
	if opts.StateDir == "" {
		opts.StateDir = "state"
	}
	started, runDir, err := runstate.NewRunDir(filepath.Join(opts.StateDir, c.Name, "runs"), time.Now)
	if err != nil {
		return err
	}
	ts := filepath.Base(runDir)
	// One id for the run, and it is a UUIDv7.
	//
	// There were two here — a "artio-run-<sha>" of the contract name and the
	// start time, and a separate UUID for OpenLineage — so one execution had
	// two names and neither was the one artio-etl or Artio Orchestra used. A UUIDv7 is
	// what those mint, it is a valid OpenLineage runId, and it sorts by
	// creation time as a string, so runs page in order without a second key.
	//
	// This is the run's identity: it names an execution, not the work the
	// execution did. What names the work is the batch key, derived from the
	// window rather than from the run (see artio-load's inmanifest.BatchKey),
	// and the two are never used for each other's job — an idempotence guard
	// keyed on a run id would never match a retry, and a log line keyed on a
	// batch key could not tell two attempts apart.
	runID, err := newRunID(started)
	if err != nil {
		return fmt.Errorf("generate run ID: %w", err)
	}
	openLineageRunID := runID
	evidenceRequested := opts.Orchestra != nil
	evidencePath := opts.EvidenceOut
	if evidenceRequested && evidencePath == "" {
		evidencePath = filepath.Join(runDir, "artio-orchestra-evidence.json")
	}
	state := &RunState{
		RunID: runID, Contract: c.Name, RunDir: runDir,
		Data: DataNotCommitted, Checkpoint: CheckpointNotApplicable,
		Evidence: EvidenceNotRequested,
	}
	if o := opts.Orchestra; o != nil {
		state.OrchestraIDs(o.CorrelationID, o.AttemptID, o.ScheduleInstanceID)
	}
	if evidenceRequested {
		state.Evidence, state.EvidencePath = EvidencePending, evidencePath
	}
	// The run's record comes before anything that can refuse the run, and says
	// that nothing was committed. Whoever started it finds the record by the
	// line below, and may start it again: without one, a refusal could not be
	// told from a run that was killed while it was sending.
	if err := saveRunState(runDir, state); err != nil {
		return fmt.Errorf("record the run's state: %w", err)
	}
	// On stdout, which an orchestrator keeps with its own run: the id that
	// run.json records, so the two can be matched without guessing by time.
	fmt.Printf("artio-run: run %s started — %s\n", runID, runDir)

	// First of the refusals, before a source is opened: a column the
	// destination's egress policy refuses must never be read, let alone
	// written or mirrored. The refusal names columns and the policy; no value
	// has been read to appear in it.
	egress, err := c.Egress()
	if err != nil {
		return err
	}
	if err := c.CheckEgress(); err != nil {
		return err
	}
	if opts.Log == nil {
		opts.Log = slog.Default()
	}
	if opts.Metrics == nil {
		opts.Metrics = metrics.Default
	}
	if opts.Secrets != nil {
		contract.SetResolver(opts.Secrets)
	}
	// Before any connection: a malformed proxy variable is refused, a proxy
	// in use is announced, and run.json records it.
	proxy, err := reverse.ProxyStartup()
	if err != nil {
		return err
	}
	// And the telemetry destinations: a malformed one refuses the run, plain
	// http to another host is warned, and run.json records each.
	telemetry, err := checkTelemetry(opts)
	if err != nil {
		return err
	}
	// One span for the run, continuing a caller's trace when TRACEPARENT is
	// set, and a logger that names the run on every line.
	ctx, runSpan := opts.Tracer.Start(parentFromEnv(context.Background()), "artio-run "+c.Name, trace.KindInternal,
		trace.Attr{Key: "artio.pipeline", Value: c.Name},
		trace.Attr{Key: "artio.flow", Value: c.Flow()},
		trace.Attr{Key: "artio.run_id", Value: runID},
	)
	defer runSpan.End()
	log := opts.Log.With("pipeline", c.Name, "run_id", runID)
	opts.Log = log
	gauges := newRunGauges(opts.Metrics)
	var extractM *extractManifest
	log.InfoContext(ctx, "run started", "flow", c.Flow(), "run_dir", runDir)

	cSHA, err := fileSHA256(contractPath)
	if err != nil {
		return fmt.Errorf("hash contract: %w", err)
	}
	live, err := governance.OpenLive(opts.EventsOut)
	if err != nil {
		return err
	}
	defer live.Close()
	stream := &liveStream{live: live, orchestra: opts.Orchestra, runID: runID}
	stream.run("STARTED")
	// Deferred so every path reports, including the ones that return early.
	// A stream whose last word is STARTED cannot be told from a process that
	// was killed, and those need telling apart.
	// settled is set once every destination has the batch, or there was none:
	// such a run succeeded as far as the data goes, whatever is left to
	// record; its exit says what that is. It is not read off err, which is
	// nil in a run that panics, too.
	settled := false
	defer func() {
		if !settled {
			stream.run("FAILED")
			return
		}
		stream.run("SUCCEEDED")
	}()

	rm := &runManifest{
		Tool: "artio-run", Proxy: proxy, Telemetry: telemetry, NativeRunID: runID, OpenLineageRunID: openLineageRunID,
		Contract: c.Name, ContractSHA256: cSHA,
		Flow: c.Flow(), Fingerprint: c.Fingerprint(), Labels: c.Labels,
		Environment: c.Environment,
		StartedAt:   started.Format(time.RFC3339Nano), Orchestra: opts.Orchestra,
		Protection: summarizeProtection(c),
		Egress:     &egress,
		CatalogTLS: c.UnverifiedCatalogs(),
	}
	for _, t := range rm.CatalogTLS {
		log.WarnContext(ctx, t.Warning())
	}
	opts.RunValues = contract.RunValues{
		StartedAt: started, RunID: runID, ContractName: c.Name,
	}
	businessDate, err := contract.NormalizeBusinessDate(opts.BusinessDate)
	if err != nil {
		return err
	}
	opts.RunValues.BusinessDate = businessDate
	rm.BusinessDateSource = "run"
	if businessDate != "" {
		rm.BusinessDateSource = "parameter"
	}
	// The control file that released this run, if one did; set once the
	// flow is known, read by the success tail below.
	var marker *Marker
	contractStateDir := filepath.Join(opts.StateDir, c.Name)
	// deliveryStarted is set once a destination has been asked to commit this
	// run's batch: from there on a failure may have left rows behind.
	deliveryStarted := false
	// replaying: what is being delivered is a batch an earlier run left owed.
	replaying := false
	// The record is about what a reader of a destination sees. outward comes
	// before each step after which one may see rows of this run: a loader, or
	// an extract that writes a mirror no catalog reads. From then on the record
	// on the disk says so, until this run has written what it knows better.
	// Files at the landed prefix, or in a mirror that a catalog reads, are
	// seen by nobody until a loader has committed them.
	saidInDoubt := false
	outward := func() error {
		if saidInDoubt {
			return nil
		}
		known := *state
		known.FilesMayLieIn = nil // what holds for the batch covers them from here on
		if err := inDoubt(runDir, known); err != nil {
			return err
		}
		saidInDoubt = true
		return nil
	}

	// deliverEvidence writes the bundle and records how that went. The
	// bundle attests to run.json, so it comes after it.
	deliverEvidence := func() {
		if !evidenceRequested {
			return
		}
		state.EvidenceAttempts++
		if err := writeGovernanceBundle(c, rm, opts, runDir); err != nil {
			state.Evidence, state.EvidenceError = EvidenceFailed, err.Error()
			log.ErrorContext(ctx, "evidence not delivered", "path", evidencePath, "error", err)
			return
		}
		state.Evidence, state.EvidenceError = EvidenceDelivered, ""
	}

	// publishMetrics publishes what was persisted: the run manifest and the
	// run state as they are on disk. Only when those cannot be read does it
	// fall back to memory, and it says so.
	publishMetrics := func(outcome string, persisted bool) {
		err := errors.New("the run state was not recorded")
		if persisted {
			err = gauges.recordDurable(runDir)
		}
		if err != nil {
			log.WarnContext(ctx, "metrics from memory: the persisted run could not be read", "error", err)
			gauges.record(c, rm, started, outcome, extractM)
			gauges.recordState(c.Name, *state)
		}
		publish(log, opts.Metrics, runDir, opts.MetricsPush, c.Name)
	}

	fail := func(err error) error {
		rm.Outcome = "failed"
		runSpan.Error(err)
		log.ErrorContext(ctx, "run failed", "error", err)
		if deliveryStarted || replaying || len(state.FilesMayLieIn) > 0 {
			state.Data = DataIncomplete
		}
		snapshot := *state
		snapshot.Settle()
		rm.Delivery = &snapshot
		writeErr := writeRunManifest(rm, runDir)
		if lineageErr := emitLineage(c, rm, opts, runDir); lineageErr != nil {
			fmt.Fprintln(os.Stderr, lineageErr)
		}
		if writeErr == nil {
			deliverEvidence()
		} else if evidenceRequested {
			state.Evidence, state.EvidenceError = EvidenceFailed, "run manifest not written: "+writeErr.Error()
		}
		stateErr := saveRunState(runDir, state)
		publishMetrics("failed", stateErr == nil && writeErr == nil)
		if writeErr != nil {
			return fmt.Errorf("%w; write run manifest: %v", err, writeErr)
		}
		if state.Evidence == EvidenceFailed {
			return fmt.Errorf("%w; write Artio Orchestra evidence: %s", err, state.EvidenceError)
		}
		if stateErr != nil {
			return fmt.Errorf("%w; write run state: %v", err, stateErr)
		}
		return err
	}

	// succeed is reached when every destination has committed the batch, or
	// when there was nothing to send. From here on nothing may be reported as
	// a failure of the data: what is left — the checkpoint, the evidence, the
	// archive — is recorded part by part, and each can be finished without
	// sending the rows again.
	succeed := func(data string) error {
		rm.Outcome = "succeeded"
		runSpan.OK()
		settled = true
		state.Data = data
		state.Checkpoint = CheckpointPending
		// Recorded before anything else is attempted, so a process that dies
		// after the commit leaves a run directory that says the rows landed.
		if err := saveRunState(runDir, state); err != nil {
			log.ErrorContext(ctx, "run state not recorded", "error", err)
		}

		// ── the checkpoint: the ledger entry, then `latest` ──────────
		var checkpointErr error
		if rm.SourcePattern != "" && rm.SourceFile != "" {
			if err := recordLanded(opts.StateDir, c.Name, rm.SourceFile, runID); err != nil {
				checkpointErr = fmt.Errorf("record landed file: %w", err)
			}
		}
		if checkpointErr == nil {
			checkpointErr = publishCheckpoint(contractStateDir, filepath.Join("runs", ts))
		}
		if checkpointErr != nil {
			state.CheckpointError = checkpointErr.Error()
			log.ErrorContext(ctx, "data committed, checkpoint pending", "error", checkpointErr)
		} else {
			state.Checkpoint = CheckpointPublished
		}

		// The contract's last word on a file: once ingested and recorded,
		// moved to the archive it names. Only after the checkpoint, so a
		// file whose ingestion is not yet recorded stays where the next run
		// looks for it.
		if checkpointErr == nil && c.Source.ArchiveTo != "" {
			if sf := sourceFile(c); sf != nil && *sf != "" && !isPattern(*sf) {
				dest, err := archiveFile(opts.StateDir, c.Name, *sf, runID, c.Source.ArchiveTo)
				if err != nil {
					state.ArchiveError = err.Error()
					fmt.Fprintf(os.Stderr, "artio-run: source not archived: %v\n", err)
				} else {
					rm.ArchivedTo = dest
					log.InfoContext(ctx, "archived", "from", *sf, "to", dest)
					fmt.Printf("artio-run: archived %s -> %s\n", *sf, dest)
					if marker != nil && marker.Path != "" {
						// The control file goes with the data it described.
						if mdest, err := archiveFile(opts.StateDir, c.Name, marker.Path, runID, c.Source.ArchiveTo); err == nil {
							fmt.Printf("artio-run: archived %s -> %s\n", marker.Path, mdest)
						} else {
							fmt.Fprintf(os.Stderr, "artio-run: marker not archived: %v\n", err)
						}
					}
				}
			}
		}

		// ── the record: run.json, lineage, evidence ──────────────────
		snapshot := *state
		snapshot.Settle()
		rm.Delivery = &snapshot
		if err := writeRunManifest(rm, runDir); err != nil {
			if evidenceRequested {
				state.Evidence, state.EvidenceError = EvidenceFailed, "run manifest not written: "+err.Error()
			}
			log.ErrorContext(ctx, "run manifest not written", "error", err)
		} else {
			if err := emitLineage(c, rm, opts, runDir); err != nil {
				// Not fatal: the rows moved. Say so loudly and carry on.
				fmt.Fprintln(os.Stderr, err)
			}
			deliverEvidence()
		}
		stateErr := saveRunState(runDir, state)
		if stateErr != nil {
			// The parts are done or not regardless; only their record is
			// missing, and the exit below still says which.
			fmt.Fprintf(os.Stderr, "artio-run: run state not recorded: %v\n", stateErr)
		}
		publishMetrics("succeeded", stateErr == nil)

		if state.Complete() {
			log.InfoContext(ctx, "run succeeded", "duration", time.Since(started).Round(time.Millisecond), "steps", len(rm.Steps))
			fmt.Printf("artio-run: run succeeded — %s\n", runDir)
			return nil
		}
		log.WarnContext(ctx, "data committed, run not finished", "pending", strings.Join(state.Pending(), ","))
		fmt.Printf("artio-run: data committed — %s; pending: %s\n", runDir, strings.Join(state.Pending(), ", "))
		return &CommittedError{State: *state}
	}

	// A previous run that committed its rows and could not record its
	// checkpoint is finished first: continuing from the run before it would
	// read its window again.
	if err := settlePendingCheckpoints(opts.StateDir, c.Name, ts); err != nil {
		return fail(fmt.Errorf("a previous run's checkpoint is pending and cannot be recorded: %w", err))
	}

	flow := c.Flow()

	// A control file, when one released the run: for a file source the
	// data file it names is the source; for any source what it promises is
	// reconciled, and every check is on the manifest.
	if opts.MarkerPath != "" {
		m, err := readMarker(opts.MarkerPath)
		if err != nil {
			return fail(err)
		}
		marker = m
		rm.Marker = m
		if m.DataFile != "" && opts.SourceFile == "" && sourceFile(c) != nil {
			if err := m.dataFileWithin(*sourceFile(c)); err != nil {
				return fail(err)
			}
			// The resolved path: every symlink in it was judged, and the
			// file there is pinned (marker.go, datafile.go).
			opts.SourceFile = m.resolved
		}
		if m.BusinessDate != "" {
			opts.RunValues.BusinessDate = m.BusinessDate
			rm.BusinessDateSource = "control file"
		}
		log.InfoContext(ctx, "control file", "marker", m.Path, "data_file", m.DataFile, "business_date", m.BusinessDate)
	}
	rm.BusinessDate = opts.RunValues.EffectiveDate()
	log.InfoContext(ctx, "business date", "date", rm.BusinessDate, "from", rm.BusinessDateSource)
	reconcile := func(checks ...Check) {
		if len(checks) == 0 {
			return
		}
		if rm.Reconciliation == nil {
			rm.Reconciliation = &Reconciliation{}
		}
		rm.Reconciliation.add(checks...)
		for _, ch := range checks {
			log.InfoContext(ctx, "reconciled", "check", ch.Check, "expected", ch.Expected, "actual", ch.Actual, "ok", ch.OK)
		}
	}

	// Which file, when the source is a landing pattern rather than a file.
	landed, pattern, err := resolveLanding(c, opts.StateDir, opts.SourceFile)
	if err != nil {
		return fail(err)
	}
	if marker != nil && landed != "" {
		checks, err := marker.reconcileFile(landed)
		reconcile(checks...)
		if err != nil {
			return fail(err)
		}
	}
	if pattern != "" && landed == "" {
		rm.SourcePattern = pattern
		rm.Note = fmt.Sprintf("no new file matches %s; nothing has landed since the last run", pattern)
		log.InfoContext(ctx, "nothing landed", "pattern", pattern)
		fmt.Printf("artio-run: %s\n", rm.Note)
		return succeed(DataNothingToCommit)
	}
	if landed != "" {
		c = withSourceFile(c, landed)
		rm.SourceFile, rm.SourcePattern = landed, pattern
		log.InfoContext(ctx, "source file", "path", landed, "pattern", pattern)
	}

	// Ask the destination before doing the work: a missing table used to cost a
	// full extract to discover.
	if err := preflightDestination(c, opts); err != nil {
		return fail(err)
	}
	// And the transfer credential: one artio-ship cannot use used to be
	// found only after the extract, or not at all.
	if err := preflightTransfer(c); err != nil {
		return fail(err)
	}

	// Finish what the last run started before starting another window. An
	// incremental extract's lower bound comes from the destinations, and that
	// answer is only meaningful once they agree.
	replayed := ""
	if opts.Incremental {
		if replayed, err = finishPreviousDeliveries(ctx, opts, c, rm, stream,
			filepath.Join(opts.StateDir, c.Name), func() error {
				if err := outward(); err != nil {
					return err
				}
				replaying = true
				return nil
			}); err != nil {
			return fail(err)
		}
		if replaying {
			// Every destination has the earlier batch, and none was asked for
			// this run's: again nothing to be in doubt about.
			replaying = false
			if err := saveRunState(runDir, state); err != nil {
				return fail(fmt.Errorf("record the run's state: %w", err))
			}
			saidInDoubt = false
		}
	}

	extractManifestPath := filepath.Join(runDir, "extract.manifest.json")

	// ── extract step ──────────────────────────────────────────────
	if flow == contract.FlowExtractIngest || flow == contract.FlowExtractTransferIngest ||
		flow == contract.FlowDirectIngest {
		argv, env, err := extractArgv(c, extractManifestPath, runDir, opts)
		if err != nil {
			return fail(err)
		}
		// Link this run's manifest to the one before it, or say why not.
		link := chainFrom(contractStateDir, replayed, resumesFromDestination(argv))
		rm.Chain = &link
		if link.Status == chainBreak {
			log.WarnContext(ctx, "manifest chain break recorded", "reason", link.Reason,
				"previous_run", link.PrevRun, "detail", link.Detail)
		}
		argv = append(argv, link.argv()...)
		// The data file the control file's check admitted must still be the
		// file that was checked, before and after. In between, artio-extract
		// reads the file artio-run opened and verified, handed over open
		// (handoff.go), never the path.
		if err := marker.stillPinned(); err != nil {
			return fail(err)
		}
		var prepare []func(*exec.Cmd)
		var handed func()
		if marker != nil && marker.pinned != nil && extractReads(c, marker.resolved) {
			f, h, err := marker.openForExtract()
			if err != nil {
				return fail(err)
			}
			if h != nil {
				argv = withDataFD(argv, h)
				prepare = append(prepare, h.attach)
				handed = func() { h.close(); f.Close() }
			}
		}
		if bare := mirrorsNoCatalogReads(c.Destination); len(bare) > 0 {
			// Whoever reads such a mirror reads its files, and the extract
			// writes them as it goes.
			known := *state
			known.FilesMayLieIn = bare
			if err := inDoubt(runDir, known); err != nil {
				return fail(err)
			}
			state.FilesMayLieIn = bare
		}
		err = execStep(ctx, opts, rm, stream, "extract", bin(opts, "artio-extract"), argv, env, prepare...)
		if handed != nil {
			handed()
		}
		if err != nil {
			_ = attachStepManifest(extractManifestPath, "extract", rm)
			return fail(err)
		}
		if err := marker.stillPinned(); err != nil {
			return fail(err)
		}
		if extractM, err = loadExtractManifest(extractManifestPath, rm); err != nil {
			return fail(err)
		}
		if marker != nil {
			// What the sender said was complete, against what was read.
			check, err := marker.reconcileRecords(int64(extractM.Output.Rows))
			if check != nil {
				reconcile(*check)
			}
			if err != nil {
				return fail(err)
			}
		}
		// Column-scoped DQ, decided by artio-extract over the written rows.
		// A failure there already stopped the step; this records the verdicts.
		rm.DQ = append(rm.DQ, extractM.DQ...)
		// Protection is only "applied" if the stage says so, from its own
		// manifest. Deriving it from the contract would be the contract
		// vouching for itself.
		if rm.Protection != nil && extractM.Tokenization != nil {
			rm.Protection.Applied = true
			rm.Protection.Note = ""
			rm.Protection.ValuesTokenized = extractM.Tokenization.ValuesTokenized
		}
		// Drift detection: run evidence vs contract declaration.
		if err := driftCheck(c, extractM); err != nil {
			return fail(err)
		}
		// History-scoped DQ.
		if res, err := historyDQ(c, extractM, contractStateDir); err != nil {
			rm.DQ = append(rm.DQ, res...)
			return fail(err)
		} else {
			rm.DQ = append(rm.DQ, res...)
		}
	}

	// A flow with no extract step takes files that somebody else made, with
	// the manifest they put beside them. Its row count is held against the
	// control file and the row-count rules here, before the transfer moves
	// anything; artio-load refuses the batch before its commit unless the
	// files hold that many rows (-verify-rows, in ingestArgvFor).
	if extractM == nil {
		alt := suppliedManifest(c)
		if _, err := os.Stat(alt); err != nil {
			return fail(fmt.Errorf("flow %s requires a manifest next to source files (%s)", flow, alt))
		}
		rows, err := suppliedRows(alt)
		if err != nil {
			return fail(err)
		}
		rm.InputRows = &rows
		if marker != nil {
			check, err := marker.reconcileRecords(int64(rows))
			if check != nil {
				reconcile(*check)
			}
			if err != nil {
				return fail(err)
			}
		}
		res, err := rowCountDQ(c, rows, "the supplied manifest states", func(r contract.Rule) (int, *dqResult) {
			return previousInputRows(r, contractStateDir)
		})
		rm.DQ = append(rm.DQ, res...)
		if err != nil {
			return fail(err)
		}
	}

	// ── transfer step ─────────────────────────────────────────────
	if flow == contract.FlowExtractTransferIngest || flow == contract.FlowTransferIngest {
		src := c.Source.Path // transfer-ingest: pre-existing files
		if extractM != nil {
			src = extractM.Output.Path
		}
		transferManifestPath := filepath.Join(runDir, "manifest_"+runID+".json")
		argv, env, err := transferArgv(c, src, runDir, runID)
		if err != nil {
			return fail(err)
		}
		if err := execStep(ctx, opts, rm, stream, "transfer", bin(opts, "artio-ship"), argv, env); err != nil {
			_ = attachStepManifest(transferManifestPath, "transfer", rm)
			return fail(err)
		}
		if err := attachStepManifest(transferManifestPath, "transfer", rm); err != nil {
			return fail(err)
		}
	}

	// ── ingest step ───────────────────────────────────────────────
	ingestManifestPath := filepath.Join(runDir, "ingest.manifest.json")
	inputManifest := extractManifestPath
	if extractM == nil {
		inputManifest = suppliedManifest(c)
	}
	// Everything that could refuse this batch has now had its say:
	// reconciliation against the sender's marker, the drift check, the
	// column-scoped DQ artio-extract evaluated over the rows it wrote, the
	// history-scoped DQ evaluated here, the transfer that puts the files where
	// the loader will look for them, and the loader invocation the contract
	// resolves to. Past this line the only thing left is delivery, so this is
	// where a batch becomes one that is owed.
	//
	// The distinction matters to recovery and nowhere else. A run that failed
	// a check also left an extract manifest behind, and ingestion was never
	// called for it precisely because it was rejected; a recovery that keys on
	// "there is a manifest" would hand that batch to the loader on the next
	// run, carrying it past the check that refused it. What is owed is not
	// what was extracted — it is what was extracted and then cleared.
	argv, env, err := ingestArgvFor(c, opts.RunValues, inputManifest, ingestManifestPath, extractM != nil,
		c.Destination.Catalog, landedBy(c, runDir, c.Destination.LandedPrefix))
	if err != nil {
		return fail(err)
	}
	if err := outward(); err != nil {
		return fail(err)
	}
	if err := markReadyForDelivery(runDir, inputManifest, extractM != nil); err != nil {
		return fail(err)
	}
	deliveryStarted, state.FilesMayLieIn = true, nil
	if err := execStep(ctx, opts, rm, stream, "ingest", bin(opts, "artio-load"), argv, env); err != nil {
		_ = attachStepManifest(ingestManifestPath, "ingest", rm)
		return fail(err)
	}
	if err := attachStepManifest(ingestManifestPath, "ingest", rm); err != nil {
		return fail(err)
	}

	// The same load into every further catalog, over the copy of the files
	// its mirror holds. One step each, named for the catalog, with its own
	// ingest manifest; the first to fail fails the run, as a mirror does,
	// and its name is in the step. The loader finds the shards already at
	// the mirror and commits them; nothing is uploaded twice.
	for _, also := range c.Destination.CatalogsAlso {
		step := "ingest:" + also.Name
		manifestPath := filepath.Join(runDir, "ingest."+also.Name+".manifest.json")
		argv, env, err := ingestArgvFor(c, opts.RunValues, inputManifest, manifestPath, extractM != nil,
			also.Catalog, also.Mirror)
		if err != nil {
			return fail(fmt.Errorf("%s: %w", step, err))
		}
		if err := execStep(ctx, opts, rm, stream, step, bin(opts, "artio-load"), argv, env); err != nil {
			_ = attachStepManifest(manifestPath, step, rm)
			return fail(fmt.Errorf("%s: %w", step, err))
		}
		if err := attachStepManifest(manifestPath, step, rm); err != nil {
			return fail(err)
		}
	}

	return succeed(DataCommitted)
}

// mirrorsNoCatalogReads are the mirrors that no entry of catalogs_also reads.
func mirrorsNoCatalogReads(d contract.Destination) []string {
	key := func(m string) string { return strings.TrimSuffix(strings.TrimSpace(m), "/") }
	read := map[string]bool{}
	for _, a := range d.CatalogsAlso {
		read[key(a.Mirror)] = true
	}
	var bare []string
	for _, m := range d.Mirrors {
		if !read[key(m)] {
			bare = append(bare, m)
		}
	}
	return bare
}

// ── argv builders ─────────────────────────────────────────────────────

func extractArgv(c *contract.Contract, manifestOut, runDir string, opts Options) ([]string, []string, error) {
	dsn, err := contract.ResolveSecret(context.Background(), c.Source.DSNRef)
	if err != nil {
		return nil, nil, err
	}
	// DSN passes as PARQ_DSN_FILE (execStep writes the file; see
	// secretFileEnv): artio-extract expands ${PARQ_DSN} itself — never argv.
	// The previous version rides alongside when the backend keeps one, so a
	// password rotated between this resolve and the connect still opens.
	env := []string{"PARQ_DSN=" + dsn.Value}
	if dsn.Previous != "" {
		env = append(env, "PARQ_DSN_PREVIOUS="+dsn.Previous)
	}
	// The run is in the name, in every flow. A transfer and a mirror put the
	// file at the destination under this name, and a table there can name it:
	// with one name for every run, each would replace the file, and the rows,
	// of the run before it. And a committed file can be traced back to the run
	// that produced it.
	base := fmt.Sprintf("%s-%s", c.Name, filepath.Base(runDir))
	out := filepath.Join(runDir, base+".parquet")
	if c.Extract.Parallel > 1 {
		out = filepath.Join(runDir, base) // a directory, whose name artio-extract puts into its files'
	}
	if c.Flow() == contract.FlowDirectIngest {
		// Straight to the destination when it is a path this machine can
		// write. When it is object storage it is not: the extract writes here
		// and artio-load pushes it outbound through the table's own FileIO,
		// which is where the cloud credentials already are. Writing to a
		// bucket from here would need a second set of them in a second binary.
		dir := runDir
		if !remotePrefix(c.Destination.LandedPrefix) {
			dir = localPath(c.Destination.LandedPrefix)
		}
		out = filepath.Join(dir, base+".parquet")
		if c.Extract.Parallel > 1 {
			out = filepath.Join(dir, base)
		}
	}
	var argv []string
	switch c.Source.Kind {
	case "sql":
		argv = []string{"sql", "-driver", c.Source.Engine, "-dsn", "${PARQ_DSN}", "-out", out}
		for _, m := range c.Destination.Mirrors {
			argv = append(argv, "-mirror", m)
		}
		if c.Source.Query != "" {
			// The query may name the run's values — ${run.business_date}
			// above all, so a table extract "for the day" reads the day the
			// control file or the operator said, not the day it ran.
			query, err := opts.RunValues.Resolve(c.Source.Query)
			if err != nil {
				return nil, nil, fmt.Errorf("source.query: %w", err)
			}
			argv = append(argv, "-query", query)
		} else {
			argv = append(argv, "-from-table", c.Source.Table)
		}
		if c.Extract.Parallel > 1 {
			argv = append(argv, "-parallel", strconv.Itoa(c.Extract.Parallel),
				"-partition-column", c.Extract.PartitionColumn)
			if c.Extract.SplitStrategy != "" {
				argv = append(argv, "-split-strategy", c.Extract.SplitStrategy)
			}
		}
		if c.Extract.WatermarkColumn != "" {
			argv = append(argv, "-watermark-column", c.Extract.WatermarkColumn)
			if opts.Incremental {
				since, err := sinceArgs(opts, c, runDir)
				if err != nil {
					return nil, nil, err
				}
				argv = append(argv, since...)
			}
		}
	case "unload":
		argv = []string{"unload", "-data", c.Source.Data, "-out", out,
			"-code-page", c.Source.CodePage,
			"-encoding", c.Source.Encoding}
		if c.Source.AsciiCharset != "" {
			argv = append(argv, "-ascii-charset", c.Source.AsciiCharset)
		}
		if c.Source.RecordFormat != "" {
			argv = append(argv, "-record-format", c.Source.RecordFormat)
		}
		if c.Source.SkipFramingCheck {
			argv = append(argv, "-skip-framing-check")
		}
		for _, m := range c.Destination.Mirrors {
			argv = append(argv, "-mirror", m)
		}
		if len(c.Source.Layout) > 0 {
			spec, jerr := json.Marshal(c.Source.Layout)
			if jerr != nil {
				return nil, nil, fmt.Errorf("layout: %w", jerr)
			}
			argv = append(argv, "-layout", string(spec))
		} else if c.Source.Copybook != "" {
			argv = append(argv, "-copybook", c.Source.Copybook)
		} else {
			argv = append(argv, "-loadcard", c.Source.Loadcard)
		}
	case "kafka":
		// A topic. The columns come from the contract because a stream cannot
		// be re-read to discover them, and -since-manifest carries the offsets
		// that make the next run continue rather than repeat.
		brokers := c.Source.Brokers
		if c.Source.BrokersRef != "" {
			if brokers, err = contract.ResolveRef(c.Source.BrokersRef); err != nil {
				return nil, nil, fmt.Errorf("source.brokers_ref: %w", err)
			}
			brokers = strings.TrimSpace(brokers)
		}
		argv = []string{"kafka", "-brokers", brokers,
			"-topic", c.Source.Topic, "-out", out,
			"-columns", strings.Join(sourceColumnNames(c), ",")}
		for _, m := range c.Destination.Mirrors {
			argv = append(argv, "-mirror", m)
		}
		// A stream is read in bounded windows and the windows do not
		// overlap: the reader stops at the end offsets it saw at start, and
		// the messages after them belong to the next run — so the next run
		// continues from them whether or not it was asked to be incremental.
		// Asking would only mean the first run to forget the flag reads the
		// whole topic again and lands every day's events as today's. With
		// no run to continue from, this is the first window.
		{
			// An incremental run continues from the latest run. With no run
			// to continue from, it is the first load, and the first load is
			// the full table: one job, run every day, whose first day is
			// naturally a full load and every later day a delta.
			since, err := sinceArgs(opts, c, runDir)
			if err != nil {
				return nil, nil, err
			}
			if len(since) > 0 {
				argv = append(argv, since...)
			} else {
				fmt.Fprintln(os.Stderr, "artio-run: no watermark on the destination and no previous run to continue from; this run is the full load")
			}
		}
	case "files":
		// A file already at rest. The converter writes Parquet and the
		// manifest together, which is what keeps the contract's fingerprint
		// and the run's in step — and for a source that is already Parquet it
		// copies rather than rewrites, so one code path covers both and the
		// destination always ends up with a manifest describing what landed.
		argv = []string{"files", "-data", c.Source.Path, "-out", out}
		if c.Source.NoHeader {
			argv = append(argv, "-no-header")
		}
		if d := c.Source.Delimiter; d != "" {
			argv = append(argv, "-delimiter", d)
		}
		if c.Source.Format != "" {
			argv = append(argv, "-format", c.Source.Format)
		}
	default:
		if !contract.IsConnector(c.Source.Kind) {
			return nil, nil, fmt.Errorf("flow requires extract but source.kind is %s", c.Source.Kind)
		}
		// A source read through a connector (artio-connect). The credential
		// travels as PARQ_DSN like the sql path's DSN; the options, which
		// never hold one, go as JSON.
		argv = []string{"connect", "-kind", c.Source.Kind, "-out", out}
		if c.Source.Query != "" {
			query, err := opts.RunValues.Resolve(c.Source.Query)
			if err != nil {
				return nil, nil, fmt.Errorf("source.query: %w", err)
			}
			argv = append(argv, "-query", query)
		} else {
			argv = append(argv, "-location", c.Source.Table)
		}
		if len(c.Source.Options) > 0 {
			raw, err := json.Marshal(c.Source.Options)
			if err != nil {
				return nil, nil, fmt.Errorf("source.options: %w", err)
			}
			argv = append(argv, "-options", string(raw))
		}
		if c.Source.Contract == "v2" {
			// Experimental. The default, v1, is left off argv so that a v1
			// run's command line is what it was before v2 existed.
			argv = append(argv, "-contract", "v2")
			if c.Extract.WatermarkColumn != "" {
				// As the sql path: the column, and the lower bound an
				// incremental run continues from.
				argv = append(argv, "-watermark-column", c.Extract.WatermarkColumn)
				if opts.Incremental {
					since, err := sinceArgs(opts, c, runDir)
					if err != nil {
						return nil, nil, err
					}
					argv = append(argv, since...)
				}
			}
		}
	}
	if spec := renameSpec(c); spec != "" {
		argv = append(argv, "-rename", spec)
	}
	if spec := dropSpec(c); spec != "" {
		argv = append(argv, "-drop", spec)
	}
	spec, err := addSpec(c, opts.RunValues)
	if err != nil {
		return nil, nil, err
	}
	if spec != "" {
		// Resolved before it reaches argv, so the run manifest records the value
		// that actually went into the file rather than the rule that produced it.
		argv = append(argv, "-add", spec)
	}
	if c.Extract.ShardBytes > 0 {
		argv = append(argv, "-shard-bytes", strconv.FormatInt(c.Extract.ShardBytes, 10))
	}
	// These govern the decode and the batch, which every run does.
	if n := c.Extract.DecodeWorkers; n > 0 {
		argv = append(argv, "-decode-workers", strconv.Itoa(n))
	}
	if n := c.Extract.BatchRows; n > 0 {
		argv = append(argv, "-batch-rows", strconv.Itoa(n))
	}
	if spec := tokenizeSpec(c); spec != "" {
		// The declaration travels as the contract wrote it. artio-extract
		// applies it between the driver and the writer, so what lands on disk
		// here — the copy that stays on the source system — is already
		// protected, not only the copy that leaves.
		argv = append(argv, "-tokenize", spec)
		// Only alongside a declaration: on a run that tokenizes nothing the
		// flag would be recorded in the manifest as a choice that had no
		// effect.
		if n := c.Extract.TokenizeWorkers; n > 0 {
			argv = append(argv, "-tokenize-workers", strconv.Itoa(n))
		}
		if n := c.Extract.VaultConcurrency; n > 0 {
			argv = append(argv, "-custody-concurrency", strconv.Itoa(n))
		}
		// Commit granularity of the assign path.
		if n := c.Extract.VaultWindow; n > 0 {
			argv = append(argv, "-vault-window", strconv.Itoa(n))
		}
	}
	if spec := dqSpec(c); spec != "" {
		// The column-scoped rules travel as the contract wrote them, so the
		// rule that was authored is the rule that runs. artio-extract evaluates
		// them over the output it just wrote; the row-count rules stay here,
		// because only this side can see the previous run.
		argv = append(argv, "-dq", spec)
	}
	argv = append(argv, "-table", c.Name, "-manifest", manifestOut)
	if d := strings.TrimSpace(c.Description); d != "" {
		// Into the manifest, because the manifest is what lineage reads. The
		// authoring tool knowing why this pipeline exists is no use to whoever
		// is looking at the table a year from now.
		argv = append(argv, "-description", d)
	}
	return argv, env, nil
}

// columnScopedChecks are evaluated by artio-extract over the written rows.
var columnScopedChecks = map[string]bool{
	"not_null": true, "accepted_values": true, "accepted_range": true,
	"matches_pattern": true, "max_length": true, "unique": true,
}

// tokColumn is the wire form of a tokenization column, for the same reason
// dqRule exists: contract.TokenColumn carries yaml tags and its json tags
// belong to a different consumer, so the wire shape is stated here rather than
// inherited by accident.
type tokColumn struct {
	Name          string `json:"name"`
	Class         string `json:"class,omitempty"`
	Mode          string `json:"mode"`
	TweakScope    string `json:"tweak_scope,omitempty"`
	MaskKeepLast  int    `json:"mask_keep_last,omitempty"`
	SubjectColumn string `json:"subject_column,omitempty"`
	SubjectType   string `json:"subject_type,omitempty"`
	Determinism   string `json:"determinism,omitempty"`
	OnUnavailable string `json:"on_unavailable,omitempty"`
}

// tokenizeSpec renders the columns artio-extract has to protect.
//
// Columns declared `none` are left out: they are classified and deliberately
// in the clear, and sending them would make the stage report protecting
// something it did not.
func tokenizeSpec(c *contract.Contract) string {
	if c.Tokenization == nil {
		return ""
	}
	var cols []tokColumn
	for _, col := range c.Tokenization.Columns {
		if col.Mode == contract.ModeNone || col.Mode == "" {
			continue
		}
		cols = append(cols, tokColumn{
			Name: col.Name, Class: string(col.Class),
			Mode: string(col.Mode), TweakScope: string(col.TweakScope),
			MaskKeepLast:  col.MaskKeepLast,
			SubjectColumn: col.SubjectColumn, SubjectType: col.SubjectType,
			Determinism: col.Determinism, OnUnavailable: col.OnUnavailable,
		})
	}
	if len(cols) == 0 {
		return ""
	}
	b, err := json.Marshal(cols)
	if err != nil {
		return ""
	}
	return string(b)
}

// dqRule is the wire form of a rule. contract.Rule carries yaml tags only, and
// relying on encoding/json's case-insensitive fallback to bridge that would be
// a silent dependency on a detail nobody would think to preserve.
type dqRule struct {
	Check   string   `json:"check"`
	Column  string   `json:"column,omitempty"`
	Columns []string `json:"columns,omitempty"`
	Values  []string `json:"values,omitempty"`
	Pattern string   `json:"pattern,omitempty"`
	Min     *float64 `json:"min,omitempty"`
	Max     *float64 `json:"max,omitempty"`
	Value   *float64 `json:"value,omitempty"`
	OnFail  string   `json:"on_fail,omitempty"`
}

// dqSpec renders the column-scoped rules as artio-extract's -dq JSON.
func dqSpec(c *contract.Contract) string {
	var rules []dqRule
	for _, r := range c.DQ.Rules {
		if !columnScopedChecks[r.Check] {
			continue
		}
		rules = append(rules, dqRule{
			Check: r.Check, Column: r.Column, Columns: r.Columns,
			Values: r.Values, Pattern: r.Pattern,
			Min: r.Min, Max: r.Max, Value: r.Value, OnFail: r.OnFail,
		})
	}
	if len(rules) == 0 {
		return ""
	}
	b, err := json.Marshal(rules)
	if err != nil {
		return ""
	}
	return string(b)
}

// sourceColumnNames are the contract's declared fields, in order. A stream has
// no schema of its own to read, so this is the schema.
func sourceColumnNames(c *contract.Contract) []string {
	out := make([]string, 0, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		out = append(out, f.Name)
	}
	return out
}

// renameSpec renders schema.fields[].target as artio-extract's -rename flag.
//
// Sorted so the argv is stable run to run: it is recorded in the run manifest,
// and a map's iteration order would make two identical runs look different.
func renameSpec(c *contract.Contract) string {
	var pairs []string
	for _, f := range c.Schema.Fields {
		if f.Target != "" {
			pairs = append(pairs, f.Name+"="+f.Target)
		}
	}
	sort.Strings(pairs)
	return strings.Join(pairs, ",")
}

// addSpec renders schema.added as artio-extract's -add flag, with every
// ${...} reference already resolved.
//
// Resolution happens here rather than in the writer so the value is fixed once
// for the whole run: an extract that took four minutes would otherwise stamp
// rows with timestamps four minutes apart, and "when did this row land" would
// have a different answer per row.
func addSpec(c *contract.Contract, values contract.RunValues) (string, error) {
	var parts []string
	for _, a := range c.Schema.Added {
		value, err := values.Resolve(a.Value)
		if err != nil {
			return "", fmt.Errorf("schema.added[%s]: %w", a.Name, err)
		}
		parts = append(parts, a.Name+":"+a.Type+"="+value)
	}
	return strings.Join(parts, ","), nil
}

// classificationSpec renders the contract's classified columns for artio-load,
// which publishes them to the catalog.
//
// Destination names, not source names. What is being described is a column in a
// table, and an access policy binds to what the table calls it — a rule written
// against CUST-ID would match nothing on a table whose column is customer_id.
//
// Skipped columns are left out: they are not in the table, and classifying a
// column that is not there would have a policy protecting nothing while
// appearing to protect something.
func classificationSpec(c *contract.Contract) string {
	if c.Tokenization == nil {
		return ""
	}
	target := make(map[string]string, len(c.Schema.Fields))
	skipped := make(map[string]bool, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		target[f.Name] = f.TargetName()
		if f.Skip {
			skipped[f.Name] = true
		}
	}

	var parts []string
	for _, col := range c.Tokenization.Columns {
		if skipped[col.Name] {
			continue
		}
		name := col.Name
		if t, ok := target[col.Name]; ok {
			name = t
		}
		parts = append(parts, fmt.Sprintf("%s=%s:%s", name, col.Class, col.Mode))
	}
	sort.Strings(parts)
	return strings.Join(parts, ",")
}

// localPath strips a file:// scheme so a path can be handed to a writer that
// takes an ordinary filesystem path.
//
// Only file:// is unwrapped: an s3:// or abfss:// prefix is left alone, because
// artio-extract cannot write there and should say so rather than silently
// producing a directory named after a URL.
func localPath(prefix string) string {
	return strings.TrimPrefix(prefix, "file://")
}

// remotePrefix reports whether a landed prefix names somewhere this machine
// cannot simply write to — object storage rather than a filesystem path.
func remotePrefix(prefix string) bool {
	if strings.HasPrefix(prefix, "file://") {
		return false
	}
	return strings.Contains(prefix, "://")
}

// dropSpec renders schema.fields[].skip as artio-extract's -drop flag.
//
// Sorted for the same reason renameSpec is: the argv is recorded in the run
// manifest, and map iteration order would make two identical runs differ.
func dropSpec(c *contract.Contract) string {
	var names []string
	for _, f := range c.Schema.Fields {
		if f.Skip {
			names = append(names, f.Name)
		}
	}
	sort.Strings(names)
	return strings.Join(names, ",")
}

// targetKeys maps merge keys from source names to destination names.
//
// Everything a contract references — tokenization columns, merge keys, DQ rules
// — is written in SOURCE names, because that is the schema the author is
// reading when they write it. Only the destination column name itself lives in
// target space. The translation therefore has to happen here, at the point the
// keys are handed to the thing that merges on the table: artio-load matches
// them against table columns, and an unaliased key would simply not be found.
func targetKeys(c *contract.Contract) []string {
	target := make(map[string]string, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		target[f.Name] = f.TargetName()
	}
	out := make([]string, 0, len(c.Destination.Load.Keys))
	for _, k := range c.Destination.Load.Keys {
		if t, ok := target[k]; ok {
			out = append(out, t)
			continue
		}
		out = append(out, k)
	}
	return out
}

// transferArgv builds the artio-ship invocation.
// SEAM: artio-ship flag spellings — true these up against `artio-ship
// --help`; kept in one place deliberately.
// landedBy is where a run's files lie at the destination, below prefix: the
// contract's landed prefix, or the path of its transfer to the same place. In
// transfer-ingest the files have the names that their sender gave them, often
// the same ones each day, so each run gets a directory of its own there: a
// table that names yesterday's file must not find today's in its place.
func landedBy(c *contract.Contract, runDir, prefix string) string {
	if c.Flow() != contract.FlowTransferIngest || prefix == "" || contract.TableRelativeMirror(prefix) {
		return prefix
	}
	return joinPrefix(prefix, filepath.Base(runDir))
}

// joinPrefix places name inside prefix. An object-store URL can carry its
// endpoint and region in a query, which stays behind the path; both are left as
// they are written, as artio-ship and artio-load take them.
func joinPrefix(prefix, name string) string {
	query := ""
	if strings.Contains(prefix, "://") && !strings.HasPrefix(prefix, "file://") {
		if i := strings.IndexByte(prefix, '?'); i >= 0 {
			prefix, query = prefix[:i], prefix[i:]
		}
	}
	return strings.TrimRight(prefix, "/") + "/" + name + query
}

func transferArgv(c *contract.Contract, src, runDir, runID string) ([]string, []string, error) {
	t := c.Transfer
	argv := []string{
		"--provider", t.Provider,
		"--bucket", t.Bucket,
		"--dest-path", landedBy(c, runDir, t.DestPath),
		"--source", src,
		"--log-dir", runDir,
		"--job-id", runID,
	}
	if t.Backend != "" {
		argv = append(argv, "--backend", t.Backend)
	}
	// auth_ref vault: paths pass through to artio-ship's native Vault
	// resolution, which reads a whole credential set from one KV path;
	// every other scheme resolves here into artio-ship's env, as
	// CLOUDCOPY_AUTH_FILE (shipauth.go).
	var env []string
	if vaultPassthrough(t.AuthRef) {
		argv = append(argv, "--vault-secret-path", strings.TrimPrefix(t.AuthRef, "vault:"))
	} else if t.AuthRef != "" {
		v, err := contract.ResolveSecret(context.Background(), t.AuthRef)
		if err != nil {
			return nil, nil, err
		}
		if err := checkTransferAuth(t, v.Value); err != nil {
			return nil, nil, err
		}
		env = append(env, "CLOUDCOPY_AUTH="+v.Value)
		if v.Previous != "" {
			env = append(env, "CLOUDCOPY_AUTH_PREVIOUS="+v.Previous)
		}
	}
	return argv, env, nil
}

func ingestArgv(c *contract.Contract, values contract.RunValues, inputManifest, manifestOut string, extracted bool) ([]string, []string, error) {
	return ingestArgvFor(c, values, inputManifest, manifestOut, extracted, c.Destination.Catalog, c.Destination.LandedPrefix)
}

// ingestArgvFor is the load into one catalog over one prefix: the
// destination's own, or a further catalog over the mirror it reads.
// watermarkArgv asks the destination catalog, with the same flags an ingest
// would use to reach it, so the two cannot drift apart about which table they
// mean.
func watermarkArgv(c *contract.Contract, catalog contract.Catalog) ([]string, []string, error) {
	props, err := contract.CatalogProps(context.Background(), catalog)
	if err != nil {
		return nil, nil, err
	}
	argv := []string{"watermark",
		"-table-format", c.Destination.Format,
		"-catalog-provider", catalog.Provider,
		"-catalog-uri", catalog.URI,
		"-table", c.Destination.Table,
	}
	env := []string{}
	if props != "" {
		env = append(env, "PUSHPARQ_CATALOG_PROPS="+props)
	}

	return argv, env, nil
}

func ingestArgvFor(c *contract.Contract, values contract.RunValues, inputManifest, manifestOut string, extracted bool,
	catalog contract.Catalog, prefix string) ([]string, []string, error) {
	props, err := contract.CatalogProps(context.Background(), catalog)
	if err != nil {
		return nil, nil, err
	}
	env := []string{}
	common := []string{
		"-table-format", c.Destination.Format,
		"-catalog-provider", catalog.Provider,
		"-catalog-uri", catalog.URI,
		"-table", c.Destination.Table,
		"-input-manifest", inputManifest,
		"-ingest-manifest", manifestOut,
		// Onto the commit, not just into the run manifest. The run manifest
		// is a file on this machine; a consumer reading the table from
		// another cloud has no way to reach it and no way to ask how far
		// this catalog has been brought.
		"-business-date", values.BusinessDate,
	}
	if props != "" {
		env = append(env, "PUSHPARQ_CATALOG_PROPS="+props)
	}
	if c.Destination.CreateIfAbsent {
		// The contract asked. Nothing else turns this on.
		common = append(common, "-create-if-absent")
	}
	if e := strings.TrimSpace(c.Destination.SchemaEvolution); e != "" && e != "none" {
		// Only when the contract asks. Absent means the loader's own default,
		// which is to refuse — one place says what happens when the table is
		// behind, rather than two that can disagree.
		common = append(common, "-schema-evolution", e)
	}
	if spec := classificationSpec(c); spec != "" {
		common = append(common, "-classification", spec, "-contract-name", c.Name)
	}
	// The column rules go to whichever binary sees the rows first, so they are
	// evaluated once per run rather than twice. With an extract step that is
	// artio-extract, which rejects a bad batch before it is written anywhere;
	// without one the files came from elsewhere and this is the only chance.
	if !extracted {
		if spec := dqSpec(c); spec != "" {
			common = append(common, "-dq", spec)
		}
		// And the row count they were judged on is the sender's statement.
		common = append(common, "-verify-rows")
	}
	if extracted {
		// artio-run linked this manifest to the run before it, and that link
		// is not part of what identifies the batch.
		common = append(common, "-run-chain")
	}
	var argv []string
	switch c.Destination.Load.Mode {
	case "append":
		if prefix == "" {
			return nil, nil, fmt.Errorf("load mode append requires destination.landed_prefix (until artio-load append -local lands)")
		}
		argv = append([]string{"append", "-object-prefix", prefix}, common...)
	case "snapshot":
		if prefix == "" {
			return nil, nil, fmt.Errorf("load mode snapshot requires destination.landed_prefix")
		}
		value, err := values.Resolve(c.SnapshotPartitionValue())
		if err != nil {
			return nil, nil, fmt.Errorf("load.partition_value: %w", err)
		}
		argv = append([]string{"snapshot", "-object-prefix", prefix,
			"-partition-column", c.Destination.Load.PartitionBy, "-partition-value", value}, common...)
	case "upsert":
		argv = append([]string{"upsert", "-key", strings.Join(targetKeys(c), ",")}, common...)
	case "scd2":
		return nil, nil, fmt.Errorf("load mode scd2: artio-load scd2 mode is designed but not yet built (enhancement list)")
	}
	return argv, env, nil
}

// ── execution ─────────────────────────────────────────────────────────

func bin(opts Options, name string) string {
	if opts.BinDir == "" {
		return name
	}
	return filepath.Join(opts.BinDir, name)
}

// liveStream reports a run's progress as it happens. Every method is nil-safe,
// so the runner needs no conditional around reporting and a run without a
// stream takes exactly the same path as one with it.
type liveStream struct {
	live      *governance.Live
	orchestra *governance.Context
	runID     string
}

func (s *liveStream) emit(event governance.EvidenceEvent) {
	if s == nil || s.live == nil || s.orchestra == nil {
		return
	}
	if err := s.live.Emit(event); err != nil {
		// Reported, never fatal. The stream is an observation of the work, not
		// part of it, the same way an unreachable lineage collector is.
		fmt.Fprintf(os.Stderr, "artio-run: event stream: %v\n", err)
	}
}

func (s *liveStream) run(status string) {
	if s == nil || s.orchestra == nil {
		return
	}
	s.emit(governance.RunEvent(s.orchestra, s.runID, status))
}

func (s *liveStream) stepStarted(name string) {
	if s == nil || s.orchestra == nil {
		return
	}
	s.emit(governance.StepStarted(s.orchestra, s.runID, name))
}

func (s *liveStream) stepFinished(rec stepRecord) {
	if s == nil || s.orchestra == nil {
		return
	}
	s.emit(governance.EventForStep(s.orchestra, s.runID, governance.Step{
		Name: rec.Name, ExitCode: rec.ExitCode, CompletedAt: rec.CompletedAt,
	}))
}

func execStep(ctx context.Context, opts Options, rm *runManifest, stream *liveStream, name, binPath string, argv, extraEnv []string, prepare ...func(*exec.Cmd)) error {
	start := time.Now()
	rec := stepRecord{Name: name, Argv: redactArgv(append([]string{binPath}, argv...)),
		StartedAt: start.UTC().Format(time.RFC3339)}
	stream.stepStarted(name)
	// A span per step, and the trace handed to the tool so that what it
	// does — a keyring call, a vault batch — lands under this step.
	ctx, span := opts.Tracer.Start(ctx, "step "+name, trace.KindInternal,
		trace.Attr{Key: "artio.step", Value: name},
		trace.Attr{Key: "process.executable.name", Value: filepath.Base(binPath)},
	)
	defer span.End()
	opts.Log.InfoContext(ctx, "step started", "step", name, "bin", binPath)
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- binPath is bin(): artio-extract, artio-ship or artio-load under -bin-dir or on PATH; argv is -flag value pairs, no shell
	cmd := exec.Command(binPath, argv...) // #nosec G204 -- binPath is bin(): artio-extract, artio-ship or artio-load under -bin-dir or on PATH; argv is -flag value pairs, and Go's flag package takes each contract value as its flag's value, no shell
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	env, cleanup, err := stepEnv(os.Environ(), extraEnv)
	if err != nil {
		return fmt.Errorf("step %s: %w", name, err)
	}
	defer cleanup()
	cmd.Env = append(env, traceEnv(ctx)...)
	for _, p := range prepare {
		p(cmd)
	}
	err = cmd.Run()
	rec.CompletedAt = time.Now().UTC().Format(time.RFC3339)
	rec.Seconds = time.Since(start).Seconds()
	span.Set("artio.step.seconds", rec.Seconds)
	if err != nil {
		if ee, ok := err.(*exec.ExitError); ok {
			rec.ExitCode = ee.ExitCode()
		} else {
			rec.ExitCode = -1
		}
		span.Set("process.exit_code", rec.ExitCode)
		span.Error(err)
		opts.Log.ErrorContext(ctx, "step failed", "step", name, "exit_code", rec.ExitCode, "error", err)
		rm.Steps = append(rm.Steps, rec)
		stream.stepFinished(rec)
		return fmt.Errorf("step %s: %w", name, err)
	}
	span.Set("process.exit_code", 0)
	opts.Log.InfoContext(ctx, "step finished", "step", name, "duration", time.Since(start).Round(time.Millisecond))
	rm.Steps = append(rm.Steps, rec)
	stream.stepFinished(rec)
	return nil
}

func loadExtractManifest(path string, rm *runManifest) (*extractManifest, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is <run dir>/extract.manifest.json (built in Run), the manifest the extract step wrote
	if err != nil {
		return nil, fmt.Errorf("extract manifest missing: %w", err)
	}
	var m extractManifest
	if err := json.Unmarshal(b, &m); err != nil {
		return nil, fmt.Errorf("parse extract manifest: %w", err)
	}
	if err := attachStepManifest(path, "extract", rm); err != nil {
		return nil, err
	}
	return &m, nil
}

func attachStepManifest(path, stepName string, rm *runManifest) error {
	digest, err := fileSHA256(path)
	if err != nil {
		return fmt.Errorf("%s manifest missing: %w", stepName, err)
	}
	for i := range rm.Steps {
		if rm.Steps[i].Name == stepName {
			rm.Steps[i].ManifestPath = path
			rm.Steps[i].ManifestSHA = digest
			return nil
		}
	}
	return fmt.Errorf("%s step record missing", stepName)
}

// ── drift + history DQ ────────────────────────────────────────────────

func driftCheck(c *contract.Contract, m *extractManifest) error {
	switch c.Policy.SchemaCheck {
	case "fingerprint":
		if m.Schema.Fingerprint != c.Fingerprint() {
			return fmt.Errorf("SCHEMA DRIFT: run fingerprint %s != contract %s\n%s",
				m.Schema.Fingerprint, c.Fingerprint(), fieldDiff(c, m))
		}
	case "names":
		want := c.NameSet()
		var extra []string
		got := map[string]bool{}
		for _, f := range m.Schema.Fields {
			u := strings.ToUpper(f.Name)
			got[u] = true
			if !want[u] {
				extra = append(extra, f.Name)
			}
		}
		var missing []string
		for n := range want {
			if !got[n] {
				missing = append(missing, n)
			}
		}
		if len(extra)+len(missing) > 0 {
			return fmt.Errorf("SCHEMA DRIFT (names): new columns %v, missing columns %v", extra, missing)
		}
	}
	return nil
}

func fieldDiff(c *contract.Contract, m *extractManifest) string {
	cf := map[string]contract.Field{}
	for _, f := range c.Schema.Fields {
		cf[strings.ToUpper(f.Name)] = f
	}
	var b strings.Builder
	seen := map[string]bool{}
	for _, f := range m.Schema.Fields {
		u := strings.ToUpper(f.Name)
		seen[u] = true
		if want, ok := cf[u]; !ok {
			fmt.Fprintf(&b, "  + %s %s nullable=%t (new in source)\n", f.Name, f.Type, f.Nullable)
		} else if want.Type != f.Type || want.Nullable != f.Nullable {
			fmt.Fprintf(&b, "  ~ %s: contract(%s,%t) run(%s,%t)\n", f.Name, want.Type, want.Nullable, f.Type, f.Nullable)
		}
	}
	for u, f := range cf {
		if !seen[u] {
			fmt.Fprintf(&b, "  - %s %s (in contract, absent from source)\n", f.Name, f.Type)
		}
	}
	return b.String()
}

// historyDQ evaluates the rules that can be answered from the extract manifest
// alone: the row count of this run, and of the one before it.
//
// The column-scoped rules — not_null, accepted_values, accepted_range,
// matches_pattern, max_length, unique — need the rows, so artio-extract
// evaluates them over the output it just wrote and returns the verdicts in its
// manifest. The split is by what each side can see, not by preference: only
// this side has the previous run, and only that side has the values.
//
// Flows with no extract step (ingest-only, transfer-ingest) receive files
// somebody else produced. Their column-scoped checks run in artio-load, and
// their row count comes from the manifest supplied with the files; see
// suppliedRows.
func historyDQ(c *contract.Contract, m *extractManifest, contractStateDir string) ([]dqResult, error) {
	return rowCountDQ(c, m.Output.Rows, "extracted", func(r contract.Rule) (int, *dqResult) {
		return previousRowCount(r, contractStateDir)
	})
}

// rowCountDQ evaluates the row-count rules on a count; previous is the count
// of the run before, or the result that stands in for the comparison.
func rowCountDQ(c *contract.Contract, rows int, counted string,
	previous func(contract.Rule) (int, *dqResult)) ([]dqResult, error) {
	var out []dqResult
	for _, r := range c.DQ.Rules {
		// An extract that returned nothing is far more often a broken query, a
		// dropped column or an outage than a genuinely quiet source, and the
		// row count is already in hand — so this is the cheap assertion that
		// separates the two. Empty is only acceptable when nobody asked.
		if r.Check == "row_count_min" {
			var min float64
			if r.Value != nil {
				min = *r.Value
			}
			if float64(rows) < min {
				res := dqResult{Check: r.Check, Verdict: "fail",
					Detail: fmt.Sprintf("%s %d rows, minimum %g", counted, rows, min)}
				if r.OnFail == "warn" {
					res.Verdict = "warn"
					out = append(out, res)
					continue
				}
				out = append(out, res)
				return out, fmt.Errorf("DQ %s failed: %s", r.Check, res.Detail)
			}
			out = append(out, dqResult{Check: r.Check, Verdict: "pass",
				Detail: fmt.Sprintf("%d rows", rows)})
			continue
		}
		if r.Check != "row_count_delta_pct_max" {
			continue
		}
		prev, res := previous(r)
		if res != nil {
			out = append(out, *res)
			if res.Verdict == VerdictIndeterminate && r.OnFail != "warn" {
				return out, fmt.Errorf("DQ %s could not be evaluated: %s (on_fail: fail; a check that "+
					"cannot compare is not a pass)", r.Check, res.Detail)
			}
			continue
		}
		deltaPct := 100.0 * float64(abs(rows-prev)) / float64(prev)
		if r.Value != nil && deltaPct > *r.Value {
			res := dqResult{Check: r.Check, Verdict: "fail",
				Detail: fmt.Sprintf("rows %d vs prior %d: delta %.1f%% > %.1f%%", rows, prev, deltaPct, *r.Value)}
			if r.OnFail == "warn" {
				res.Verdict = "warn"
				out = append(out, res)
				continue
			}
			out = append(out, res)
			return out, fmt.Errorf("DQ %s failed: %s", r.Check, res.Detail)
		}
		out = append(out, dqResult{Check: r.Check, Verdict: "pass",
			Detail: fmt.Sprintf("delta %.1f%%", deltaPct)})
	}
	return out, nil
}

// suppliedManifest is the manifest that comes with the source files in a flow
// with no extract step.
func suppliedManifest(c *contract.Contract) string { return c.Source.Path + ".manifest.json" }

// suppliedRows is the row count that manifest states. A manifest that states
// none is refused: absent and zero are different facts.
func suppliedRows(path string) (int, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is <source.path>.manifest.json of the contract being run; only its row count is used
	if err != nil {
		return 0, err
	}
	var m struct {
		Output struct {
			Rows *int `json:"rows"`
		} `json:"output"`
	}
	if err := json.Unmarshal(b, &m); err != nil {
		return 0, fmt.Errorf("parse %s: %w", path, err)
	}
	if m.Output.Rows == nil || *m.Output.Rows < 0 {
		return 0, fmt.Errorf("%s states no row count", path)
	}
	return *m.Output.Rows, nil
}

// previousInputRows is previousRowCount for a flow with no extract step: the
// count the newest successful run recorded (run.json, input_rows). A run that
// found no new file recorded none and is passed over. So is one of a version
// before counts were recorded; when there are only such runs the rule has
// nothing to compare with yet, and says so.
func previousInputRows(r contract.Rule, contractStateDir string) (int, *dqResult) {
	stop := func(verdict, reason, detail string) (int, *dqResult) {
		res := &dqResult{Check: r.Check, Verdict: verdict, Reason: reason, Detail: detail}
		if verdict == VerdictIndeterminate {
			res.OnFail = r.OnFail
		}
		return 0, res
	}
	names, err := runNames(contractStateDir)
	if err != nil {
		return stop(VerdictIndeterminate, "baseline_unreadable", err.Error())
	}
	succeeded := false
	for i := len(names) - 1; i >= 0; i-- {
		rm, err := readRunManifest(filepath.Join(contractStateDir, "runs", names[i]))
		if errors.Is(err, fs.ErrNotExist) {
			continue // this run, or one that never wrote its manifest and did not succeed
		}
		if err != nil {
			return stop(VerdictIndeterminate, "baseline_damaged", err.Error())
		}
		if rm.Outcome != "succeeded" {
			continue
		}
		succeeded = true
		if rm.InputRows == nil {
			continue
		}
		if *rm.InputRows == 0 {
			return stop(VerdictIndeterminate, "zero_baseline",
				"the prior run carried 0 rows: a percentage change from zero is undefined")
		}
		return *rm.InputRows, nil
	}
	if succeeded {
		return stop(VerdictNotApplicable, "no_recorded_count",
			"no earlier run of this contract recorded a row count to compare with")
	}
	return stop(VerdictNotApplicable, "first_run",
		"first run of this contract: no earlier row count to compare with")
}

// previousRowCount is the row count the delta is measured against, or the
// result that stands in for the comparison when there is none to make.
//
// Four answers, and they are kept apart because they are different claims: a
// count to compare with; a verified first run, where the check does not apply;
// a baseline that exists and cannot be read or parsed; and a baseline of zero,
// against which no percentage means anything. The last two are indeterminate,
// never a pass — a pass is a comparison that was made.
func previousRowCount(r contract.Rule, contractStateDir string) (int, *dqResult) {
	indeterminate := func(reason, detail string) (int, *dqResult) {
		return 0, &dqResult{Check: r.Check, Verdict: VerdictIndeterminate, Reason: reason,
			Detail: detail, OnFail: r.OnFail}
	}
	prevPath, err := previousExtractManifest(contractStateDir)
	if errors.Is(err, errNoPreviousRun) {
		return 0, &dqResult{Check: r.Check, Verdict: VerdictNotApplicable, Reason: "first_run",
			Detail: "first run of this contract: no earlier row count to compare with"}
	}
	if err != nil {
		return indeterminate("baseline_unreadable", err.Error())
	}
	if err := refuseAltered(prevPath); err != nil {
		return indeterminate("baseline_damaged", err.Error())
	}
	b, err := os.ReadFile(prevPath) // #nosec G304 -- prevPath is <contract state>/runs/<ts>/extract.manifest.json from previousExtractManifest; readLatest refuses a latest pointer that is not runs/<ts>
	if err != nil {
		return indeterminate("baseline_unreadable", fmt.Sprintf("prior manifest %s cannot be read: %v", prevPath, err))
	}
	var prev struct {
		Output struct {
			Rows *int `json:"rows"`
		} `json:"output"`
	}
	if err := json.Unmarshal(b, &prev); err != nil {
		return indeterminate("baseline_damaged", fmt.Sprintf("prior manifest %s is damaged: %v", prevPath, err))
	}
	if prev.Output.Rows == nil {
		return indeterminate("baseline_damaged", fmt.Sprintf("prior manifest %s records no row count", prevPath))
	}
	if *prev.Output.Rows == 0 {
		return indeterminate("zero_baseline", "the prior run extracted 0 rows: a percentage change from zero is undefined")
	}
	return *prev.Output.Rows, nil
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}

// sinceArgs decides where this incremental run continues from.
//
// The destination table first, because that is where the watermark lives: the
// fact belongs with the effect, so any machine can ask it and two machines
// cannot hold different answers about one contract. The local manifest chain
// is the fallback — for a destination not yet loaded by a version that records
// the watermark, and for the window before the first such load. It is a cache
// now rather than the owner.
//
// Nothing back from the destinations and a verified first run locally means
// reading from the beginning, which is what a first run does. Local history
// that exists and cannot be read is not a first run: it is refused, because
// an unbounded read on top of a window a destination already holds lands its
// rows again.
func sinceArgs(opts Options, c *contract.Contract, runDir string) ([]string, error) {
	column, value, state := watermarkAcrossDestinations(opts, c)
	switch state {
	case watermarkAgreed:
		return []string{"-since-watermark-column", column, "-since-watermark-value", value}, nil

	case watermarkNoTable:
		// No destination has the table: never created, or dropped since. It
		// holds nothing, so this is a first run whatever the local history
		// says. Continuing from that history loaded only the rows past the
		// watermark of a table that no longer exists, and reported success.
		return nil, nil

	case watermarkUnreachable:
		// value carries the catalog that could not be reached.
		return nil, fmt.Errorf(
			"cannot tell where %s has got to: %s did not answer. It may be unreachable, or the "+
				"table may not be there yet, or its artio-load may predate the watermark "+
				"subcommand. Extracting now would guess at a window some destination may "+
				"already hold", c.Destination.Table, value)

	case watermarkDisagrees:
		// Every destination was asked and they are not at the same place, and
		// the batch that would have put that right has already been replayed
		// by the time this is reached. Falling back to the last successful
		// manifest here would extract a *wider* window than the one a
		// destination is missing — the rows it already has, plus the new ones
		// — and a wider window is a different batch: a different upper bound
		// and a different row count make a different batch key, so the replay
		// guard lets it in and the rows that did land land again.
		//
		// Losing a window and duplicating one are both wrong. Refusing is not:
		// the state is nameable, an operator can act on it, and nothing is
		// written in the meantime.
		return nil, fmt.Errorf(
			"the destinations are not at the same watermark and replaying the last batch did not "+
				"put that right: %s is at %q. Extracting now would re-read rows a destination "+
				"already holds and append them again. Bring the destinations level before "+
				"continuing", c.Destination.Table, value)

	default: // watermarkAbsent
		// No destination records a watermark: nothing here has been loaded by
		// a version that writes one. The local chain is the answer until one
		// has been, and it advances only after a wholly successful run.
		prev, err := previousExtractManifest(filepath.Dir(filepath.Dir(runDir)))
		if errors.Is(err, errNoPreviousRun) {
			return nil, nil
		}
		if err != nil {
			return nil, fmt.Errorf(
				"cannot tell where %s continues from: no destination records a watermark, and the "+
					"local checkpoint cannot be used: %w. Refusing to read from the beginning, which "+
					"would re-read rows the destination already holds; repair the checkpoint and run "+
					"again", c.Destination.Table, err)
		}
		if err := refuseAltered(prev); err != nil {
			return nil, fmt.Errorf(
				"cannot tell where %s continues from: no destination records a watermark, and the "+
					"local checkpoint cannot be used: %w. Its watermark decides which rows are read, "+
					"so continuing from it could skip rows or read them twice; restore the manifest "+
					"and run again", c.Destination.Table, err)
		}

		return []string{"-since-manifest", prev}, nil
	}
}

// watermarkState says what asking every destination produced.
type watermarkState int

const (
	// watermarkAbsent: no destination carries one.
	watermarkAbsent watermarkState = iota
	// watermarkAgreed: every destination carries the same one.
	watermarkAgreed
	// watermarkDisagrees: they carry different ones, so the contract as a
	// whole is not at any single window.
	watermarkDisagrees
	// watermarkUnreachable: one of them could not be asked, so where the
	// contract has got to is unknown rather than disputed.
	watermarkUnreachable
	// watermarkNoTable: no destination has the table at all, so there is
	// nothing to continue from.
	watermarkNoTable
)

// watermarkFromDestination asks the destination table how far the source had
// been read when it was last loaded.
//
// This is where the watermark lives now. It used to live in a symlink in the
// state directory of whichever machine ran the last load — the fact that
// decides what the next extract reads, on one machine's local disk, so losing
// that machine started every contract again from nothing and running the same
// contract from two machines gave each its own idea of where it had got to,
// with no way to notice they disagreed.
//
// It is asked of artio-load rather than read directly, because opening a
// catalog is artio-load's job and this binary builds argv for it. Two lines
// come back, column then value, so a value containing anything at all needs no
// quoting. Nothing back means the table has no watermark — a first run, or a
// contract that is not incremental — which is not an error.
// finishPreviousDeliveries re-offers the last run's cleared batch to every
// destination before a new window is extracted.
//
// The fan-out is one process per catalog, so a run can commit to the
// destination and fail at a mirror. What is then owed is that exact batch —
// the files are still where they landed and the manifest that describes them
// is still in the run directory — and re-offering it is cheap and safe: the
// replay guard is keyed on the batch, so a destination that already has it
// does nothing.
//
// Only a batch a run had cleared for delivery is owed. See
// markReadyForDelivery: a run that was refused by a check left an extract
// manifest behind too, and that manifest is not a pending delivery.
//
// Extracting a new window instead is the thing to avoid, and it is not enough
// to extract the *missing* window either. The next extraction's window would
// start where the last successful run ended and finish wherever the source is
// now, which is wider than the batch a mirror is missing: it re-reads rows the
// destination already holds. A wider window is a different batch — a different
// upper bound and a different row count make a different batch key — so the
// guard admits it and the rows that landed land again. Losing a window and
// duplicating one are both wrong; replaying the batch that was actually owed
// is neither.
//
// A replay that fails leaves the run refusing to go on, because the alternative
// is stacking a second unfinished window on the first.
//
// The run directory of a batch that was replayed is returned: its rows are now
// in every destination, so its manifest is the one the next is linked to.
func finishPreviousDeliveries(ctx context.Context, opts Options, c *contract.Contract,
	rm *runManifest, stream *liveStream, contractStateDir string, outward func() error) (replayedRunDir string, err error) {
	ready, dir, ok := unfinishedBatch(contractStateDir)
	if !ok {
		return "", nil
	}
	manifest := ready.InputManifest
	fmt.Fprintf(os.Stderr, "artio-run: a previous run left deliveries unfinished; re-offering %s "+
		"to every destination before extracting\n", manifest)

	for i, catalog := range destinationCatalogs(c) {
		step, prefix := "replay:destination", landedBy(c, dir, c.Destination.LandedPrefix)
		if i > 0 {
			also := c.Destination.CatalogsAlso[i-1]
			step, prefix = "replay:"+also.Name, also.Mirror
		}
		out := filepath.Join(dir, fmt.Sprintf("replay.%d.ingest.manifest.json", i))
		argv, env, err := ingestArgvFor(c, opts.RunValues, manifest, out, ready.Extracted, catalog, prefix)
		if err != nil {
			return "", fmt.Errorf("%s: %w", step, err)
		}
		if err := outward(); err != nil {
			return "", err
		}
		if err := execStep(ctx, opts, rm, stream, step, bin(opts, "artio-load"), argv, env); err != nil {
			return "", fmt.Errorf("%s: %w", step, err)
		}
	}

	if !ready.Extracted {
		return "", nil // somebody else's manifest: not a link of this chain
	}
	return dir, nil
}

// readyForDelivery is the marker a run writes once a batch has passed every
// check and has nothing left but delivery. It names the batch rather than
// implying it, so a recovery does not have to reconstruct which manifest the
// ingest step was about — in a transfer-ingest or ingest-only flow that is not
// the run directory's extract manifest but one sitting beside the source files.
type readyForDelivery struct {
	// InputManifest is the batch: the manifest artio-load is given.
	InputManifest string `json:"input_manifest"`
	// Extracted says whether this run produced it, which decides how the
	// loader is invoked.
	Extracted bool `json:"extracted"`
}

const readyForDeliveryFile = "ready-for-delivery.json"

// markReadyForDelivery records that a batch has been cleared.
func markReadyForDelivery(runDir, inputManifest string, extracted bool) error {
	data, err := json.Marshal(readyForDelivery{InputManifest: inputManifest, Extracted: extracted})
	if err != nil {
		return err
	}

	return os.WriteFile(filepath.Join(runDir, readyForDeliveryFile), append(data, '\n'), 0o600)
}

// unfinishedBatch is the batch the most recent unfinished run had cleared for
// delivery, if there is one.
//
// "Unfinished" is what `latest` says: it is flipped inside the success path, so
// any run directory newer than the one it names is a run that did not finish.
// A run with no marker is one that never got as far as being owed anything —
// it failed before the batch was cleared, or was refused by a check — and
// there is nothing to re-offer. Older runs are still worth looking at: a run
// that fails its DQ does not settle a delivery an earlier one left owed.
func unfinishedBatch(contractStateDir string) (readyForDelivery, string, bool) {
	runs := filepath.Join(contractStateDir, "runs")
	entries, err := os.ReadDir(runs)
	if err != nil {
		return readyForDelivery{}, "", false
	}
	// A pointer that cannot be read leaves newestDone empty, so every owed
	// batch is offered again; the replay guard makes that safe, and the
	// checkpoint itself has already been settled or refused before this.
	newestDone := ""
	if target, err := readLatest(contractStateDir); err == nil {
		newestDone = filepath.Base(target)
	}
	names := make([]string, 0, len(entries))
	for _, e := range entries {
		if e.IsDir() {
			names = append(names, e.Name())
		}
	}
	sort.Strings(names)
	for i := len(names) - 1; i >= 0; i-- {
		if names[i] <= newestDone {
			return readyForDelivery{}, "", false // nothing newer than the last run that finished
		}
		runDir := filepath.Join(runs, names[i])
		data, err := os.ReadFile(filepath.Join(runDir, readyForDeliveryFile)) // #nosec G304 -- runDir is <-state>/<contract>/runs/<ts> as listed by this function; reads its ready-for-delivery.json
		if err != nil {
			continue
		}
		var ready readyForDelivery
		if err := json.Unmarshal(data, &ready); err != nil || ready.InputManifest == "" {
			continue
		}
		if _, err := os.Stat(ready.InputManifest); err != nil {
			// The marker outlived the batch it names. Nothing can be replayed,
			// and pretending otherwise would be worse than saying so.
			continue
		}

		return ready, runDir, true
	}

	return readyForDelivery{}, "", false
}

// watermarkAcrossDestinations asks every catalog this contract writes to, and
// answers only when they agree.
//
// A contract with mirrors has more than one destination, and the primary is
// not all of them. When the primary commits and a mirror does not — the fan-out
// is one process per catalog, so a failure part way through is ordinary — the
// primary's table says the window is done and the mirror has never seen it.
// Advancing on the primary alone starts the next extraction past a window one
// destination is still missing, and nothing goes back for it: the replay guard
// only refuses work it is offered, and that work is never offered again.
//
// Disagreement therefore means the contract as a whole has not reached any
// watermark, and the caller falls back to the local manifest chain — which
// advances only after a wholly successful run and so still names the last
// window every destination received. That is what the chain was doing before
// the watermark moved onto the table, by accident rather than by design, and
// it is worth keeping on purpose.
//
// Compared rather than ordered, deliberately. The value is opaque here: a SQL
// watermark is a column's maximum and a Kafka one is a JSON array of
// per-partition offsets, and there is no ordering over both. Equality is
// enough to answer the only question being asked, which is whether every
// destination is at the same place.
func watermarkAcrossDestinations(opts Options, c *contract.Contract) (column, value string, state watermarkState) {
	catalogs := destinationCatalogs(c)
	seen, missing := 0, 0
	for _, catalog := range catalogs {
		gotColumn, gotValue, asked, noTable := watermarkFromCatalog(opts, c, catalog)
		if noTable {
			missing++
		}
		if !asked {
			// The question could not be put. Nothing can be concluded about
			// where this destination has got to, so nothing can be concluded
			// about the contract, and saying the destinations disagree would
			// be describing a data problem that has not been shown to exist.
			return "", catalog.URI, watermarkUnreachable
		}
		if gotColumn == "" {
			// A destination with no watermark at all. If others have one they
			// are ahead of it, which is disagreement; if none does, the
			// contract has not been loaded by a version that records one.
			continue
		}
		seen++
		if column == "" {
			column, value = gotColumn, gotValue
			continue
		}
		if gotColumn != column || gotValue != value {
			return column, value, watermarkDisagrees
		}
	}
	switch {
	case missing == len(catalogs):
		return "", "", watermarkNoTable
	case seen == 0:
		return "", "", watermarkAbsent
	case seen < len(catalogs):
		return column, value, watermarkDisagrees
	}

	return column, value, watermarkAgreed
}

// destinationCatalogs is every catalog this contract commits into: the
// destination and each further one it names.
func destinationCatalogs(c *contract.Contract) []contract.Catalog {
	out := []contract.Catalog{c.Destination.Catalog}
	for _, also := range c.Destination.CatalogsAlso {
		out = append(out, also.Catalog)
	}

	return out
}

// watermarkFromCatalog asks one catalog where its table has got to.
//
// asked reports whether the question was answered at all, which is a different
// thing from the answer being empty and has to stay separate. A catalog that
// is down, a table that is not there yet and a artio-load older than this one
// all fail the command; a catalog that answers and has no watermark yet is a
// destination nothing has loaded through a recording version.
//
// Collapsing the two produced a refusal that misdescribed itself. Stopping the
// mirror in the qualification exercise made it unreachable, the empty answer
// read as disagreement, and the run stopped saying "the destinations are not
// at the same watermark and replaying the last batch did not put that right" —
// which sends an operator looking for a data problem when a container is down.
//
// noTable reports that the catalog answered that the table is not there,
// which artio-load says as the single line "absent".
func watermarkFromCatalog(opts Options, c *contract.Contract, catalog contract.Catalog) (column, value string, asked, noTable bool) {
	argv, env, err := watermarkArgv(c, catalog)
	if err != nil {
		return "", "", false, false
	}
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- artio-load under -bin-dir or on PATH (bin); argv from watermarkArgv is -flag value pairs, no shell
	cmd := exec.Command(bin(opts, "artio-load"), argv...) // #nosec G204 -- artio-load under -bin-dir or on PATH (bin); argv from watermarkArgv is -flag value pairs, and Go's flag package takes each contract value as its flag's value, no shell
	childEnv, cleanup, err := stepEnv(os.Environ(), env)
	if err != nil {
		return "", "", false, false
	}
	defer cleanup()
	cmd.Env = childEnv
	out, err := cmd.Output()
	if err != nil {
		return "", "", false, false
	}
	text := strings.TrimRight(string(out), "\n")
	if text == "absent" {
		return "", "", true, true
	}
	lines := strings.SplitN(text, "\n", 2)
	if len(lines) != 2 || lines[0] == "" {
		return "", "", true, false // answered, and has none
	}

	return lines[0], lines[1], true, false
}

// ── run manifest ──────────────────────────────────────────────────────

func writeRunManifest(rm *runManifest, runDir string) error {
	rm.CompletedAt = time.Now().UTC().Format(time.RFC3339Nano)
	rm.SelfSHA256 = ""
	pre, err := json.MarshalIndent(rm, "", "  ")
	if err != nil {
		return err
	}
	sum := sha256.Sum256(pre)
	rm.SelfSHA256 = "sha256:" + hex.EncodeToString(sum[:])
	final, err := json.MarshalIndent(rm, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(runDir, "run.json"), append(final, '\n'), 0o600)
}

// emitLineage builds, records and transmits the run's OpenLineage events.
//
// Unconditional, unlike the Artio Orchestra bundle. Artio Orchestra adds tenant and project identity
// to an event; it is not the reason the event exists, and gating lineage behind
// it meant an ordinary run emitted a run id and nothing else.
//
// A collector that cannot be reached is reported, not fatal: lineage
// transmission is not part of the data path, and a pipeline that moved its rows
// correctly did so whether or not Marquez was listening. The events are on disk
// either way.
func emitLineage(c *contract.Contract, rm *runManifest, opts Options, runDir string) error {
	events := governance.BuildEvents(opts.Orchestra, governance.Run{
		NativeRunID: rm.NativeRunID, OpenLineageRunID: rm.OpenLineageRunID,
		JobName: c.Name, Outcome: rm.Outcome,
		StartedAt: rm.StartedAt, CompletedAt: rm.CompletedAt,
		BusinessDate:      rm.BusinessDate,
		SchemaFingerprint: rm.Fingerprint,
		RunManifestPath:   filepath.Join(runDir, "run.json"),
		JobDescription:    "artio ingestion: " + c.Flow(),
		Inputs:            []governance.LineageDataset{lineageDataset(sourceLineageRef(c), c.Schema.Fields)},
		Outputs:           []governance.LineageDataset{outputDataset(c, destinationLineageRef(c))},
	})
	path := filepath.Join(runDir, "openlineage.json")
	if err := governance.WriteEvents(path, events); err != nil {
		return err
	}
	// A run that sent nothing should not report success for it. Not fatal: the
	// caller prints this and carries on, and the events are on disk either way.
	if len(events) > 0 && opts.LineageURL == "" {
		return fmt.Errorf(
			"lineage: %d events written to %s but not transmitted: no collector "+
				"configured (set -openlineage-url or OPENLINEAGE_URL). They can "+
				"be replayed from that file", len(events), path)
	}
	if opts.LineageURL == "" {
		return nil
	}
	client, err := lineageClient()
	if err != nil {
		return &governance.EmitError{URL: opts.LineageURL, Total: len(events), Err: err}
	}
	return governance.Emit(client, opts.LineageURL, events)
}

func writeGovernanceBundle(c *contract.Contract, rm *runManifest, opts Options, runDir string) error {
	if opts.Orchestra == nil {
		return nil
	}
	path := opts.EvidenceOut
	if path == "" {
		path = filepath.Join(runDir, "artio-orchestra-evidence.json")
	}
	steps := make([]governance.Step, 0, len(rm.Steps))
	for _, step := range rm.Steps {
		steps = append(steps, governance.Step{
			Name: step.Name, ExitCode: step.ExitCode,
			CompletedAt: step.CompletedAt, ManifestPath: step.ManifestPath,
		})
	}
	var dq []governance.DQResult
	for _, d := range rm.DQ {
		dq = append(dq, governance.DQResult{Check: d.Check, Verdict: d.Verdict, Detail: d.Detail,
			Reason: d.Reason, OnFail: d.OnFail})
	}
	var delivery *governance.Delivery
	if rm.Delivery != nil {
		delivery = &governance.Delivery{Data: rm.Delivery.Data, Checkpoint: rm.Delivery.Checkpoint,
			RowsMustNotBeResent: rm.Delivery.RowsMustNotBeResent}
	}
	return governance.Write(path, opts.Orchestra, governance.Run{
		DQ: dq, Delivery: delivery,
		NativeRunID: rm.NativeRunID, OpenLineageRunID: rm.OpenLineageRunID,
		JobName: c.Name, Outcome: rm.Outcome,
		StartedAt: rm.StartedAt, CompletedAt: rm.CompletedAt,
		BusinessDate:      rm.BusinessDate,
		SchemaFingerprint: rm.Fingerprint,
		RunManifestPath:   filepath.Join(runDir, "run.json"), Steps: steps,
		Inputs:  []governance.LineageDataset{lineageDataset(sourceLineageRef(c), c.Schema.Fields)},
		Outputs: []governance.LineageDataset{outputDataset(c, destinationLineageRef(c))},
	})
}

func sourceLineageRef(c *contract.Contract) contract.LineageRef {
	if c.Source.Lineage.Namespace != "" {
		return c.Source.Lineage
	}
	switch c.Source.Kind {
	case "sql":
		name := c.Source.Table
		if name == "" {
			sum := sha256.Sum256([]byte(c.Source.Query))
			name = "query/" + hex.EncodeToString(sum[:12])
		}
		sourceID := sha256.Sum256([]byte(c.Source.DSNRef))
		return contract.LineageRef{
			Namespace: "urn:xogta:source:" + c.Source.Engine + ":" + hex.EncodeToString(sourceID[:12]),
			Name:      name,
		}
	case "unload":
		return fileLineageRef(c.Source.Data)
	case "files", "kafka":
		return fileLineageRef(c.Source.Path)
	}
	if contract.IsConnector(c.Source.Kind) {
		// The source is the connector's host (or, with none, its credential's
		// reference), never a value from it; the dataset is its table or query.
		name := c.Source.Table
		if name == "" {
			sum := sha256.Sum256([]byte(c.Source.Query))
			name = "query/" + hex.EncodeToString(sum[:12])
		}
		where := c.Source.Options["host"]
		if where == "" {
			where = c.Source.DSNRef
		}
		sourceID := sha256.Sum256([]byte(where))
		return contract.LineageRef{
			Namespace: "urn:xogta:source:" + c.Source.Kind + ":" + hex.EncodeToString(sourceID[:12]),
			Name:      name,
		}
	}
	return fileLineageRef(c.Source.Path)
}

func destinationLineageRef(c *contract.Contract) contract.LineageRef {
	if c.Destination.Lineage.Namespace != "" {
		return c.Destination.Lineage
	}
	return contract.LineageRef{Namespace: c.Destination.Catalog.URI, Name: c.Destination.Table}
}

func fileLineageRef(path string) contract.LineageRef {
	absolute, err := filepath.Abs(path)
	if err != nil {
		absolute = path
	}
	return contract.LineageRef{
		Namespace: "file://" + filepath.ToSlash(filepath.Dir(absolute)),
		Name:      filepath.Base(absolute),
	}
}

// lineageDataset describes the SOURCE side, in source terms.
//
// The type is the source descriptor, which is the right answer here: this
// dataset is the copybook-described file, and `display:cat0:x10` is what the
// copybook said. Where a physical type was recorded it is preferred, because
// `utf8` is legible to a reader who has never seen a COBOL PIC clause.
func lineageDataset(ref contract.LineageRef, fields []contract.Field) governance.LineageDataset {
	lineageFields := make([]governance.LineageField, 0, len(fields))
	for _, field := range fields {
		t := field.Type
		if field.PhysicalType != "" {
			t = field.PhysicalType
		}
		lineageFields = append(lineageFields, governance.LineageField{Name: field.Name, Type: t})
	}
	return governance.LineageDataset{Namespace: ref.Namespace, Name: ref.Name, Fields: lineageFields}
}

// destinationFields renders the output side in the destination's own type
// system, because that is what the dataset in the lineage graph actually is.
// Publishing `display:cat0:x10` as the type of an Iceberg column states
// something untrue about a table anyone can go and read.
func destinationFields(fields []contract.Field) []contract.Field {
	out := make([]contract.Field, 0, len(fields))
	for _, f := range fields {
		f.Name = f.TargetName()
		if dt := f.DestinationType(); dt != "" {
			f.Type = dt
			f.PhysicalType = ""
		}
		out = append(out, f)
	}
	return out
}

// outputDataset is the destination, with per-column provenance attached.
//
// Ingestion is 1-1: every output column comes from exactly one source column,
// either carried through or tokenized. It is no longer name-for-name, though —
// a field may carry an alias renaming it in the destination, which is precisely
// the case where lineage earns its keep: `customer_id` in the warehouse and
// `CUST-ID` on the mainframe are not visibly the same column to anyone reading
// the table, and the derivation is the only thing that says they are.
//
// The mapping was never populated at all before, so BuildColumnLineage always
// saw an empty derivation list and returned nil — the columnLineage facet
// existed in code and never in an event.
func outputDataset(c *contract.Contract, ref contract.LineageRef) governance.LineageDataset {
	// The destination dataset is described in destination names, so an aliased
	// column appears in the facet as the warehouse actually spells it.
	// Only the written columns: a skipped column is not in the table, and
	// publishing it as an output would describe a schema nobody can query.
	fields := destinationFields(c.WrittenFields())
	for _, a := range c.Schema.Added {
		fields = append(fields, contract.Field{Name: a.Name, Type: a.Type})
	}
	ds := lineageDataset(ref, fields)

	// Tokenization names SOURCE columns: the author is reading the source
	// schema when they classify, and one namespace throughout is the only way
	// to avoid "which name do I write here?" on every reference in the file.
	mode := map[string]governance.ColumnMode{}
	if c.Tokenization != nil {
		for _, col := range c.Tokenization.Columns {
			switch col.Mode {
			case contract.ModeVaultToken:
				mode[col.Name] = governance.ColumnVaultToken
			case contract.ModeFPE:
				mode[col.Name] = governance.ColumnFPE
			case contract.ModeEncrypt:
				mode[col.Name] = governance.ColumnEncrypt
			case contract.ModeNone:
				// Classified, carried in the clear. Distinct from passthrough:
				// that means nobody classified it, this means somebody did and
				// decided not to protect it.
				mode[col.Name] = governance.ColumnClassifiedClear
			}
		}
	}

	written := c.WrittenFields()
	derivations := make([]governance.ColumnDerivation, 0, len(written))
	for _, field := range written {
		m, ok := mode[field.Name]
		if !ok {
			m = governance.ColumnPassthrough
		}
		derivations = append(derivations, governance.ColumnDerivation{
			Output: field.TargetName(), InputField: field.Name, Mode: m,
		})
	}
	// Added columns are outputs with no input column. They still need a
	// derivation, or CheckCoverage reports them as unmapped outputs — which is
	// the correct complaint for a column nobody can explain, and the wrong one
	// for a column whose origin is written down in the contract.
	for _, a := range c.Schema.Added {
		derivations = append(derivations, governance.ColumnDerivation{
			Output: a.Name, Mode: governance.ColumnGenerated,
		})
	}

	ds.ColumnDerivations = derivations
	return ds
}

// newRunID returns a UUIDv7: 48 bits of Unix milliseconds, then version,
// randomness and variant per RFC 9562. Time-ordered, so ids sort by creation
// as strings — which is what lets a run list be paged without a second sort,
// and is the reason artio-etl's run manifests require this shape.
func newRunID(at time.Time) (string, error) {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		return "", err
	}
	ms := at.UTC().UnixMilli()
	value[0] = byte(ms >> 40) // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[1] = byte(ms >> 32) // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[2] = byte(ms >> 24) // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[3] = byte(ms >> 16) // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[4] = byte(ms >> 8)  // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[5] = byte(ms)       // #nosec G115 -- UUIDv7: big-endian packing of the 48-bit millisecond timestamp, one byte at a time
	value[6] = (value[6] & 0x0f) | 0x70
	value[8] = (value[8] & 0x3f) | 0x80

	return fmt.Sprintf("%x-%x-%x-%x-%x", value[0:4], value[4:6], value[6:8], value[8:10], value[10:16]), nil
}

func fileSHA256(path string) (string, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is the contract file (run argument or evidence -contract) or a step manifest in this run's directory (attachStepManifest); read only to sha256 it
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(sum[:]), nil
}
