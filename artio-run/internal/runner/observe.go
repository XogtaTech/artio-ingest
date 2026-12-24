package runner

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

// Observability for a single run.
//
// A run is a process that starts, does its work and exits, so nothing can
// scrape it. Its metrics are therefore the state of its last run, written
// as gauges: pushed to a Pushgateway when one is configured, and always
// written beside the run manifest as a textfile the node exporter can
// serve. Counters would be wrong here — a counter that restarts from zero
// with every process tells Prometheus nothing it can rate — and "what did
// the last run of this pipeline do, and when" is the question a dashboard
// actually asks. A run count over time falls out of changes() on the start
// timestamp.
//
// Every gauge is grouped by pipeline on the gateway, so a push replaces
// the previous run of the same pipeline and nothing else.

// runGauges are written once, at the end of a run.
type runGauges struct {
	info      *metrics.GaugeVec // artio_run_info{pipeline,flow,run_id,outcome}
	started   *metrics.GaugeVec // artio_run_last_started_timestamp_seconds
	duration  *metrics.GaugeVec // artio_run_last_duration_seconds
	succeeded *metrics.GaugeVec // artio_run_last_succeeded (1 or 0)
	stepSecs  *metrics.GaugeVec // artio_run_last_step_seconds{step}
	stepExit  *metrics.GaugeVec // artio_run_last_step_exit_code{step}
	rows      *metrics.GaugeVec // artio_run_last_rows_extracted
	tokenized *metrics.GaugeVec // artio_run_last_values_tokenized
	dq        *metrics.GaugeVec // artio_run_last_dq_checks{verdict}
	committed *metrics.GaugeVec // artio_run_last_data_committed (1 or 0)
	stage     *metrics.GaugeVec // artio_run_last_stage_state{stage,state}
	chain     *metrics.GaugeVec // artio_run_last_chain_state{state}
}

// The states each stage can be in, so a gauge for every one is written and
// a dashboard can select the one that is 1 without guessing what exists.
var stageStates = map[string][]string{
	"data":       {DataNotCommitted, DataIncomplete, DataCommitted, DataNothingToCommit},
	"checkpoint": {CheckpointNotApplicable, CheckpointPending, CheckpointPublished},
	"evidence":   {EvidenceNotRequested, EvidencePending, EvidenceDelivered, EvidenceFailed},
}

func newRunGauges(reg *metrics.Registry) *runGauges {
	return &runGauges{
		info: reg.NewGauge("artio_run_info",
			"The last run of each pipeline: always 1, the labels are the point.", "pipeline", "flow", "run_id", "outcome"),
		started: reg.NewGauge("artio_run_last_started_timestamp_seconds",
			"When the last run started, as a Unix timestamp.", "pipeline"),
		duration: reg.NewGauge("artio_run_last_duration_seconds",
			"How long the last run took, end to end.", "pipeline"),
		succeeded: reg.NewGauge("artio_run_last_succeeded",
			"1 if the last run finished everything: data, checkpoint and evidence. "+
				"0 otherwise; see artio_run_last_data_committed before acting on a 0.", "pipeline"),
		committed: reg.NewGauge("artio_run_last_data_committed",
			"1 if the last run's rows are in the destination (or may be, partly): "+
				"never resend them. 0 if no destination was asked to commit.", "pipeline"),
		stage: reg.NewGauge("artio_run_last_stage_state",
			"The last run's data, checkpoint and evidence states: 1 for the state each is in.",
			"pipeline", "stage", "state"),
		chain: reg.NewGauge("artio_run_last_chain_state",
			"How the last run's extract manifest is linked to the run before: 1 for first, linked or break. "+
				"All 0 when the run extracted nothing.", "pipeline", "state"),
		stepSecs: reg.NewGauge("artio_run_last_step_seconds",
			"How long each step of the last run took.", "pipeline", "step"),
		stepExit: reg.NewGauge("artio_run_last_step_exit_code",
			"Exit code of each step of the last run.", "pipeline", "step"),
		rows: reg.NewGauge("artio_run_last_rows_extracted",
			"Rows the last run's extract step wrote.", "pipeline"),
		tokenized: reg.NewGauge("artio_run_last_values_tokenized",
			"Values the last run protected in-stream (vault-token, fpe, pseudonymize, mask).", "pipeline"),
		dq: reg.NewGauge("artio_run_last_dq_checks",
			"Data-quality checks in the last run, by verdict.", "pipeline", "verdict"),
	}
}

// record fills the gauges from the finished run manifest.
func (g *runGauges) record(c *contract.Contract, rm *runManifest, started time.Time, outcome string, m *extractManifest) {
	p := c.Name
	g.info.With(p, c.Flow(), rm.NativeRunID, outcome).Set(1)
	g.started.With(p).Set(float64(started.Unix()))
	g.duration.With(p).Set(time.Since(started).Seconds())
	if outcome == "succeeded" {
		g.succeeded.With(p).Set(1)
	} else {
		g.succeeded.With(p).Set(0)
	}
	for _, st := range rm.Steps {
		g.stepSecs.With(p, st.Name).Set(st.Seconds)
		g.stepExit.With(p, st.Name).Set(float64(st.ExitCode))
	}
	if m != nil {
		g.rows.With(p).Set(float64(m.Output.Rows))
		if m.Tokenization != nil {
			g.tokenized.With(p).Set(float64(m.Tokenization.ValuesTokenized))
		}
	}
	g.recordChain(p, rm.Chain)
	for _, v := range []string{VerdictPass, VerdictWarn, VerdictFail, VerdictNotApplicable, VerdictIndeterminate} {
		g.dq.With(p, v).Set(0)
	}
	for _, d := range rm.DQ {
		gauge := g.dq.With(p, d.Verdict)
		gauge.Set(gauge.Value() + 1)
	}
}

func (g *runGauges) recordChain(pipeline string, link *chainRecord) {
	for _, st := range []string{chainFirst, chainLinked, chainBreak} {
		v := 0.0
		if link != nil && link.Status == st {
			v = 1
		}
		g.chain.With(pipeline, st).Set(v)
	}
}

// recordState fills the stage gauges, and the success gauge from them: a run
// succeeded when nothing is left to do, and its rows are committed when any
// destination may hold them.
func (g *runGauges) recordState(pipeline string, s RunState) {
	s.settle()
	for stage, states := range stageStates {
		current := map[string]string{"data": s.Data, "checkpoint": s.Checkpoint, "evidence": s.Evidence}[stage]
		for _, st := range states {
			v := 0.0
			if st == current {
				v = 1
			}
			g.stage.With(pipeline, stage, st).Set(v)
		}
	}
	if s.RowsMustNotBeResent {
		g.committed.With(pipeline).Set(1)
	} else {
		g.committed.With(pipeline).Set(0)
	}
	if s.Complete() {
		g.succeeded.With(pipeline).Set(1)
	} else {
		g.succeeded.With(pipeline).Set(0)
	}
}

// recordDurable fills every gauge from what the run persisted — run.json, the
// run state and the extract manifest in the run directory — so the metrics say
// what the record says and nothing the process merely believed.
func (g *runGauges) recordDurable(runDir string) error {
	rm, err := readRunManifest(runDir)
	if err != nil {
		return err
	}
	st, err := LoadRunState(runDir)
	if err != nil {
		return err
	}
	p := rm.Contract
	g.info.With(p, rm.Flow, rm.NativeRunID, rm.Outcome).Set(1)
	started, err := time.Parse(time.RFC3339Nano, rm.StartedAt)
	if err != nil {
		return fmt.Errorf("run.json started_at: %w", err)
	}
	g.started.With(p).Set(float64(started.Unix()))
	if completed, err := time.Parse(time.RFC3339Nano, rm.CompletedAt); err == nil {
		g.duration.With(p).Set(completed.Sub(started).Seconds())
	}
	for _, step := range rm.Steps {
		g.stepSecs.With(p, step.Name).Set(step.Seconds)
		g.stepExit.With(p, step.Name).Set(float64(step.ExitCode))
	}
	if data, err := os.ReadFile(filepath.Join(runDir, "extract.manifest.json")); err == nil { // #nosec G304 -- runDir is this run's directory under -state, or the one findRunDir accepted for `artio-run evidence` because it holds run.json; fixed file name
		var m extractManifest
		if json.Unmarshal(data, &m) == nil {
			g.rows.With(p).Set(float64(m.Output.Rows))
			if m.Tokenization != nil {
				g.tokenized.With(p).Set(float64(m.Tokenization.ValuesTokenized))
			}
		}
	}
	g.recordChain(p, rm.Chain)
	for _, v := range []string{VerdictPass, VerdictWarn, VerdictFail, VerdictNotApplicable, VerdictIndeterminate} {
		g.dq.With(p, v).Set(0)
	}
	for _, d := range rm.DQ {
		gauge := g.dq.With(p, d.Verdict)
		gauge.Set(gauge.Value() + 1)
	}
	g.recordState(p, st)
	return nil
}

// publish writes the registry beside the run manifest and pushes it when a
// gateway is configured. Neither failure is the run's failure: the rows
// moved, and a metrics sink that is down must not make a good run look
// bad. Both are reported.
func publish(log *slog.Logger, reg *metrics.Registry, runDir, gateway, pipeline string) {
	if err := reg.WriteFile(filepath.Join(runDir, "metrics.prom")); err != nil {
		log.Warn("writing run metrics", "error", err)
	}
	if gateway == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := reg.Push(ctx, gateway, "artio-run", map[string]string{"pipeline": pipeline}); err != nil {
		// The origin only: the gateway's path or query can carry a tenant
		// or a token (governance.Origin).
		log.Warn("pushing run metrics", "gateway", governance.Origin(gateway), "error", err)
	}
}

// traceparentEnv is how the trace reaches a child tool: the W3C header
// value in an environment variable of the same name, which is the
// convention command-line tools have settled on.
const traceparentEnv = "TRACEPARENT"

func traceEnv(ctx context.Context) []string {
	sc := trace.ContextOf(ctx)
	if !sc.Valid() {
		return nil
	}
	return []string{traceparentEnv + "=" + trace.Format(sc)}
}

// ParentFromEnv continues a trace a caller started, when artio-run is
// itself a child of something traced.
func parentFromEnv(ctx context.Context) context.Context {
	if sc, ok := trace.Parse(os.Getenv(traceparentEnv)); ok {
		return trace.ContextWithRemote(ctx, sc)
	}
	return ctx
}
