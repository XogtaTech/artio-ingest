package runner

import (
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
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
			"1 if the last run succeeded, 0 if it failed.", "pipeline"),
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
		g.stepSecs.With(p, st.Name).Set(st.seconds)
		g.stepExit.With(p, st.Name).Set(float64(st.ExitCode))
	}
	if m != nil {
		g.rows.With(p).Set(float64(m.Output.Rows))
		if m.Tokenization != nil {
			g.tokenized.With(p).Set(float64(m.Tokenization.ValuesTokenized))
		}
	}
	for _, v := range []string{"pass", "warn", "fail"} {
		g.dq.With(p, v).Set(0)
	}
	for _, d := range rm.DQ {
		gauge := g.dq.With(p, d.Verdict)
		gauge.Set(gauge.Value() + 1)
	}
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
		log.Warn("pushing run metrics", "gateway", gateway, "error", err)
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
