package runner

import (
	"context"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

type memExporter struct {
	mu    sync.Mutex
	spans []*trace.Span
}

func (m *memExporter) Export(_ context.Context, s []*trace.Span) error {
	m.mu.Lock()
	m.spans = append(m.spans, s...)
	m.mu.Unlock()
	return nil
}

// A run is one trace with a span per step, its tools inherit the trace
// through TRACEPARENT, and its metrics land both beside the manifest and
// on the Pushgateway, grouped by pipeline so the next run replaces them.
func TestARunIsTracedAndItsMetricsArePublished(t *testing.T) {
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	inputPath := filepath.Join(tempDir, "input.parquet")
	os.WriteFile(inputPath, []byte("parquet"), 0o640)
	c := testContract(contract.FlowExtractTransferIngest, inputPath)
	writeExtractManifest(t, inputPath+".manifest.json", inputPath, c.Fingerprint(), nil)
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	traceOut := filepath.Join(tempDir, "traceparents")
	t.Setenv("TEST_PARQ_TRACE_OUT", traceOut)
	t.Setenv("TRACEPARENT", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
	contractPath := filepath.Join(tempDir, "contract.yaml")
	os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640)

	var pushed struct {
		mu   sync.Mutex
		path string
		body string
	}
	gw := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		pushed.mu.Lock()
		pushed.path, pushed.body = r.URL.Path, string(b)
		pushed.mu.Unlock()
	}))
	defer gw.Close()

	exp := &memExporter{}
	tp := trace.New("artio-run", exp)
	reg := metrics.NewRegistry()
	stateDir := filepath.Join(tempDir, "state")
	err := Run(c, contractPath, Options{
		StateDir: stateDir, BinDir: binDir,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Tracer: tp, Metrics: reg, MetricsPush: gw.URL,
	})
	if err != nil {
		t.Fatalf("run: %v", err)
	}
	tp.Shutdown(context.Background())

	// Spans: three steps and the run, all in the caller's trace.
	var names []string
	for _, s := range exp.spans {
		names = append(names, s.Context().TraceID.String()+" "+spanName(s))
	}
	want := []string{"step extract", "step transfer", "step ingest", "artio-run " + c.Name}
	if len(exp.spans) != len(want) {
		t.Fatalf("spans %v", names)
	}
	for i, s := range exp.spans {
		if spanName(s) != want[i] {
			t.Errorf("span %d = %q, want %q", i, spanName(s), want[i])
		}
		if s.Context().TraceID.String() != "4bf92f3577b34da6a3ce929d0e0e4736" {
			t.Errorf("span %q is not in the caller's trace", spanName(s))
		}
	}

	// Each tool saw a traceparent from its own step's span.
	seen, _ := os.ReadFile(traceOut)
	lines := strings.Split(strings.TrimSpace(string(seen)), "\n")
	if len(lines) < 3 {
		t.Fatalf("tools recorded %q", seen)
	}
	stepSpan := map[string]string{}
	for _, s := range exp.spans[:3] {
		stepSpan[strings.TrimPrefix(spanName(s), "step ")] = s.Context().SpanID.String()
	}
	for _, line := range lines {
		tool, tpv, _ := strings.Cut(line, " ")
		sc, ok := trace.Parse(tpv)
		if !ok {
			t.Errorf("%s got TRACEPARENT %q", tool, tpv)
			continue
		}
		if sc.SpanID.String() == "00f067aa0ba902b7" {
			continue // the catalog preflight is not a step; it inherits the caller's context
		}
		step := map[string]string{"artio-extract": "extract", "artio-ship": "transfer", "artio-load": "ingest"}[tool]
		if sc.SpanID.String() != stepSpan[step] {
			t.Errorf("%s ran under span %s, want its step's %s", tool, sc.SpanID, stepSpan[step])
		}
	}

	// Metrics: on the gateway, grouped by pipeline, and in the run directory.
	pushed.mu.Lock()
	defer pushed.mu.Unlock()
	if pushed.path != "/metrics/job/artio-run/pipeline/"+c.Name {
		t.Fatalf("pushed to %q", pushed.path)
	}
	for _, line := range []string{
		`artio_run_last_succeeded{pipeline="` + c.Name + `"} 1`,
		`artio_run_last_rows_extracted{pipeline="` + c.Name + `"} 1`,
		`artio_run_last_step_exit_code{pipeline="` + c.Name + `",step="extract"} 0`,
		`artio_run_last_step_exit_code{pipeline="` + c.Name + `",step="transfer"} 0`,
		`artio_run_last_step_exit_code{pipeline="` + c.Name + `",step="ingest"} 0`,
		`artio_run_last_dq_checks{pipeline="` + c.Name + `",verdict="fail"} 0`,
	} {
		if !strings.Contains(pushed.body, line+"\n") {
			t.Errorf("missing %q in pushed metrics:\n%s", line, pushed.body)
		}
	}
	// The run id is a UUIDv7 — one shape across artio-run, artio-etl and Artio Orchestra,
	// so a run can be followed between them. Asserted as a shape rather than a
	// prefix, because the prefix was the thing that made it a third scheme.
	runInfo := regexp.MustCompile(`artio_run_info\{pipeline="` + regexp.QuoteMeta(c.Name) +
		`",flow="extract-transfer-ingest",run_id="[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}",outcome="succeeded"\} 1`)
	if !runInfo.MatchString(pushed.body) {
		t.Errorf("no artio_run_info with a UUIDv7 run id in\n%s", pushed.body)
	}
	latest, _ := os.Readlink(filepath.Join(stateDir, c.Name, "latest"))
	file, err := os.ReadFile(filepath.Join(stateDir, c.Name, latest, "metrics.prom"))
	if err != nil {
		t.Fatalf("metrics.prom beside the manifest: %v", err)
	}
	if string(file) != pushed.body {
		t.Fatal("the file and the push differ")
	}
}

func TestAFailedRunPublishesItsFailure(t *testing.T) {
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	os.MkdirAll(binDir, 0o755)
	installFakeTools(t, binDir)
	// An extract that exits 3.
	os.WriteFile(filepath.Join(binDir, "artio-extract"), []byte("#!/bin/sh\nexit 3\n"), 0o750)
	inputPath := filepath.Join(tempDir, "input.parquet")
	os.WriteFile(inputPath, []byte("parquet"), 0o640)
	c := testContract(contract.FlowExtractIngest, inputPath)
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	contractPath := filepath.Join(tempDir, "contract.yaml")
	os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640)

	exp := &memExporter{}
	tp := trace.New("artio-run", exp)
	reg := metrics.NewRegistry()
	err := Run(c, contractPath, Options{
		StateDir: filepath.Join(tempDir, "state"), BinDir: binDir,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Tracer: tp, Metrics: reg,
	})
	if err == nil {
		t.Fatal("a failing extract did not fail the run")
	}
	tp.Shutdown(context.Background())
	out := reg.String()
	for _, line := range []string{
		`artio_run_last_succeeded{pipeline="` + c.Name + `"} 0`,
		`artio_run_last_step_exit_code{pipeline="` + c.Name + `",step="extract"} 3`,
	} {
		if !strings.Contains(out, line+"\n") {
			t.Errorf("missing %q in\n%s", line, out)
		}
	}
	if !strings.Contains(out, `outcome="failed"`) {
		t.Error("artio_run_info does not say failed")
	}
	if len(exp.spans) != 2 || spanStatus(exp.spans[0]) != trace.StatusError || spanStatus(exp.spans[1]) != trace.StatusError {
		t.Fatalf("expected the step and run spans to be marked failed; got %d spans", len(exp.spans))
	}
}
