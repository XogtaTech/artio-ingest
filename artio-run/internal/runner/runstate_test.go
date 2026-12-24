package runner

import (
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-obs/metrics"
	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

// ── A1: a verdict says whether a comparison was made ─────────────────────

// seedRun writes a finished run under the contract state directory: its run
// manifest and, when manifest is not nil, its extract manifest's bytes.
func seedRun(t *testing.T, contractStateDir, name, outcome string, manifest []byte) string {
	t.Helper()
	runDir := filepath.Join(contractStateDir, "runs", name)
	if err := os.MkdirAll(runDir, 0o700); err != nil {
		t.Fatal(err)
	}
	rm := runManifest{NativeRunID: name, Outcome: outcome, Contract: "c",
		StartedAt: "2026-12-20T00:00:00Z", CompletedAt: "2026-12-20T00:00:01Z"}
	if manifest != nil {
		rm.Steps = []stepRecord{{Name: "extract"}}
		if err := os.WriteFile(filepath.Join(runDir, "extract.manifest.json"), manifest, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	data, _ := json.Marshal(rm)
	if err := os.WriteFile(filepath.Join(runDir, "run.json"), data, 0o600); err != nil {
		t.Fatal(err)
	}
	return runDir
}

func pointLatest(t *testing.T, contractStateDir, name string) {
	t.Helper()
	if err := publishLatest(contractStateDir, filepath.Join("runs", name)); err != nil {
		t.Fatal(err)
	}
}

func deltaRule(onFail string) contract.Rule {
	v := 50.0
	return contract.Rule{Check: "row_count_delta_pct_max", Value: &v, OnFail: onFail}
}

// A real pass, a first run, a zero denominator and a damaged prior manifest
// are four different facts, and each comes out as its own result. None of the
// last three is a pass, and under on_fail: fail neither of the indeterminate
// ones lets the run through.
func TestTheRowCountDeltaSaysWhetherItCompared(t *testing.T) {
	current := &extractManifest{}
	current.Output.Rows = 100

	for _, tc := range []struct {
		name        string
		seed        func(t *testing.T, dir string)
		wantVerdict string
		wantReason  string
		strictFails bool
	}{
		{
			name: "a real pass",
			seed: func(t *testing.T, dir string) {
				seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"output":{"rows":90}}`))
				pointLatest(t, dir, "20261219T000000Z")
			},
			wantVerdict: VerdictPass,
		},
		{
			name:        "a verified first run",
			seed:        func(t *testing.T, dir string) {},
			wantVerdict: VerdictNotApplicable, wantReason: "first_run",
		},
		{
			name: "a zero denominator",
			seed: func(t *testing.T, dir string) {
				seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"output":{"rows":0}}`))
				pointLatest(t, dir, "20261219T000000Z")
			},
			wantVerdict: VerdictIndeterminate, wantReason: "zero_baseline", strictFails: true,
		},
		{
			name: "a damaged prior manifest",
			seed: func(t *testing.T, dir string) {
				seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"output":{"rows":`))
				pointLatest(t, dir, "20261219T000000Z")
			},
			wantVerdict: VerdictIndeterminate, wantReason: "baseline_damaged", strictFails: true,
		},
		{
			name: "a prior manifest that names no row count",
			seed: func(t *testing.T, dir string) {
				seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"schema":{}}`))
				pointLatest(t, dir, "20261219T000000Z")
			},
			wantVerdict: VerdictIndeterminate, wantReason: "baseline_damaged", strictFails: true,
		},
		{
			name: "history that exists behind a missing pointer",
			seed: func(t *testing.T, dir string) {
				seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"output":{"rows":90}}`))
			},
			wantVerdict: VerdictIndeterminate, wantReason: "baseline_unreadable", strictFails: true,
		},
		{
			name: "a pointer to a run whose manifest has gone",
			seed: func(t *testing.T, dir string) {
				runDir := seedRun(t, dir, "20261219T000000Z", "succeeded", []byte(`{"output":{"rows":90}}`))
				pointLatest(t, dir, "20261219T000000Z")
				os.Remove(filepath.Join(runDir, "extract.manifest.json"))
			},
			wantVerdict: VerdictIndeterminate, wantReason: "baseline_unreadable", strictFails: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			for _, onFail := range []string{"fail", "warn"} {
				dir := t.TempDir()
				tc.seed(t, dir)
				c := &contract.Contract{DQ: contract.DQ{Rules: []contract.Rule{deltaRule(onFail)}}}
				res, err := historyDQ(c, current, dir)
				if len(res) != 1 {
					t.Fatalf("on_fail %s: results %+v", onFail, res)
				}
				if res[0].Verdict != tc.wantVerdict || res[0].Reason != tc.wantReason {
					t.Errorf("on_fail %s: verdict %q reason %q, want %q %q (%s)", onFail,
						res[0].Verdict, res[0].Reason, tc.wantVerdict, tc.wantReason, res[0].Detail)
				}
				if wantErr := tc.strictFails && onFail == "fail"; (err != nil) != wantErr {
					t.Errorf("on_fail %s: error %v, want error: %v", onFail, err, wantErr)
				}
			}
		})
	}
}

// The verdicts, with their reasons, reach the run manifest and the evidence
// bundle: a reader of either can tell a first run from a pass.
func TestTheBundleCarriesTheVerdictAndItsReason(t *testing.T) {
	dir, opts, c, contractPath := committedRunFixture(t)
	c.DQ.Rules = append(c.DQ.Rules, deltaRule("fail"))
	evidence := filepath.Join(dir, "evidence.json")
	opts.EvidenceOut = evidence
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatal(err)
	}
	var bundle governance.Bundle
	readJSON(t, evidence, &bundle)
	if len(bundle.DQ) != 1 || bundle.DQ[0].Verdict != VerdictNotApplicable || bundle.DQ[0].Reason != "first_run" {
		t.Fatalf("bundle dq = %+v", bundle.DQ)
	}
	if bundle.Delivery == nil || bundle.Delivery.Data != DataCommitted || !bundle.Delivery.RowsMustNotBeResent {
		t.Fatalf("bundle delivery = %+v", bundle.Delivery)
	}

	// The second run compares and passes, and says so in the same place.
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatal(err)
	}
	bundle = governance.Bundle{}
	readJSON(t, evidence, &bundle)
	if len(bundle.DQ) != 1 || bundle.DQ[0].Verdict != VerdictPass || bundle.DQ[0].Reason != "" {
		t.Fatalf("second run's bundle dq = %+v", bundle.DQ)
	}
}

// ── A2: checkpoint errors are not a first run ────────────────────────────

// Losing access to an existing checkpoint cannot start a full read, and
// putting the checkpoint right resumes from the batch it named.
func TestALostCheckpointNeverStartsAFullRead(t *testing.T) {
	for _, tc := range []struct {
		name   string
		damage func(t *testing.T, contractStateDir string) (repair func())
	}{
		{
			name: "pointer unreadable",
			damage: func(t *testing.T, dir string) func() {
				if os.Geteuid() == 0 {
					t.Skip("root reads a file whatever its mode")
				}
				link := filepath.Join(dir, "latest")
				if err := os.Chmod(link, 0); err != nil {
					t.Fatal(err)
				}
				return func() { os.Chmod(link, 0o600) }
			},
		},
		{
			name: "pointer damaged",
			damage: func(t *testing.T, dir string) func() {
				link := filepath.Join(dir, "latest")
				good, _ := os.ReadFile(link)
				os.WriteFile(link, []byte("\x00garbage\n"), 0o600)
				return func() { os.WriteFile(link, good, 0o600) }
			},
		},
		{
			name: "pointer missing beside successful runs",
			damage: func(t *testing.T, dir string) func() {
				link := filepath.Join(dir, "latest")
				good, _ := os.ReadFile(link)
				os.Remove(link)
				return func() { os.WriteFile(link, good, 0o600) }
			},
		},
		{
			name: "the run it names has lost its manifest",
			damage: func(t *testing.T, dir string) func() {
				target, err := readLatest(dir)
				if err != nil {
					t.Fatal(err)
				}
				m := filepath.Join(dir, target, "extract.manifest.json")
				good, _ := os.ReadFile(m)
				os.Remove(m)
				return func() { os.WriteFile(m, good, 0o600) }
			},
		},
		{
			// Its watermark is where the next read starts.
			name: "the manifest it names was altered",
			damage: func(t *testing.T, dir string) func() {
				target, err := readLatest(dir)
				if err != nil {
					t.Fatal(err)
				}
				m := filepath.Join(dir, target, "extract.manifest.json")
				good, _ := os.ReadFile(m)
				os.WriteFile(m, append([]byte(" "), good...), 0o600)
				return func() { os.WriteFile(m, good, 0o600) }
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// A filesystem without symlinks, so the pointer is a file a
			// permission can be taken from.
			noSymlinks(t)
			dir, opts, c, contractPath := committedRunFixture(t)
			opts.Incremental = true
			since := filepath.Join(dir, "since")
			t.Setenv("TEST_EXTRACT_SINCE_OUT", since)
			if err := Run(c, contractPath, opts); err != nil {
				t.Fatal(err)
			}
			contractStateDir := filepath.Join(opts.StateDir, c.Name)
			target, err := readLatest(contractStateDir)
			if err != nil {
				t.Fatal(err)
			}
			expected := filepath.Join(contractStateDir, target, "extract.manifest.json")

			repair := tc.damage(t, contractStateDir)
			err = Run(c, contractPath, opts)
			if err == nil {
				t.Fatal("a run with a lost checkpoint went ahead")
			}
			if got := lines(t, since); len(got) != 1 {
				t.Fatalf("extractions %v: the damaged checkpoint led to a read", got)
			}

			repair()
			if err := Run(c, contractPath, opts); err != nil {
				t.Fatalf("after repair: %v", err)
			}
			got := lines(t, since)
			if len(got) != 2 || got[0] != "-" || got[1] != expected {
				t.Fatalf("extractions continued from %v, want [- %s]", got, expected)
			}
		})
	}
}

// Where symlinks are not available the pointer is a regular file, written by
// rename and read back; a pointer that cannot be written is an error, not a
// success with a stale pointer.
func TestThePointerIsPublishedAtomicallyAndChecked(t *testing.T) {
	noSymlinks(t)
	dir := t.TempDir()
	if err := publishLatest(dir, "runs/20261220T000000Z"); err != nil {
		t.Fatal(err)
	}
	info, err := os.Lstat(filepath.Join(dir, "latest"))
	if err != nil || !info.Mode().IsRegular() {
		t.Fatalf("pointer is not a regular file: %v %v", info, err)
	}
	if got, err := readLatest(dir); err != nil || got != filepath.Join("runs", "20261220T000000Z") {
		t.Fatalf("readLatest = %q, %v", got, err)
	}

	blocked := t.TempDir()
	if err := os.Mkdir(filepath.Join(blocked, "latest"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := publishLatest(blocked, "runs/20261220T000000Z"); err == nil {
		t.Fatal("a pointer that could not be written was reported as published")
	}
}

// A run whose rows committed and whose checkpoint could not be recorded says
// exactly that, and the next run records it before reading anything: it
// continues from the batch that committed, not the one before.
func TestDataCommittedCheckpointPendingIsRecordedAndSettled(t *testing.T) {
	noSymlinks(t)
	dir, opts, c, contractPath := committedRunFixture(t)
	opts.Incremental = true
	since := filepath.Join(dir, "since")
	t.Setenv("TEST_EXTRACT_SINCE_OUT", since)

	// Run one succeeds and sets the checkpoint.
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatal(err)
	}
	// Run two commits, and the state directory then refuses the pointer.
	saved := publishCheckpoint
	publishCheckpoint = func(string, string) error { return errors.New("read-only file system") }
	t.Cleanup(func() { publishCheckpoint = saved })
	err := Run(c, contractPath, opts)
	var committed *CommittedError
	if !errors.As(err, &committed) {
		t.Fatalf("run two: %v, want a CommittedError", err)
	}
	st := committed.State
	if st.Data != DataCommitted || st.Checkpoint != CheckpointPending || !st.RowsMustNotBeResent {
		t.Fatalf("state %+v", st)
	}
	onDisk, err := LoadRunState(st.RunDir)
	if err != nil || onDisk.Checkpoint != CheckpointPending || onDisk.Data != DataCommitted {
		t.Fatalf("run-state.json %+v, %v", onDisk, err)
	}
	runTwoManifest := filepath.Join(st.RunDir, "extract.manifest.json")

	// Run three, with the pointer still blocked, refuses: it reads nothing.
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("run three went ahead with the checkpoint unrecordable")
	}
	if got := lines(t, since); len(got) != 2 {
		t.Fatalf("extractions %v", got)
	}

	// Repaired, run four records run two's checkpoint first and continues
	// from run two's batch.
	publishCheckpoint = saved
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatalf("run four: %v", err)
	}
	got := lines(t, since)
	if len(got) != 3 || got[2] != runTwoManifest {
		t.Fatalf("run four continued from %v, want %s", got, runTwoManifest)
	}
	settled, _ := LoadRunState(st.RunDir)
	if settled.Checkpoint != CheckpointPublished {
		t.Fatalf("run two's state after settling: %+v", settled)
	}
}

// ── A3: one run, one story ───────────────────────────────────────────────

// With the destination committed and the evidence directory unavailable, the
// error, run.json, run-state.json and the metrics all say the rows are in and
// must not be sent again; retrying the evidence alone delivers it without
// moving any data, and every reader then says the run is finished.
func TestCommittedRowsWithUndeliverableEvidenceAgreeEverywhere(t *testing.T) {
	dir, opts, c, contractPath := committedRunFixture(t)
	applied := filepath.Join(dir, "applied")
	t.Setenv("TEST_APPLIED_FILE", applied)
	reg := metrics.NewRegistry()
	opts.Metrics = reg
	blocker := filepath.Join(dir, "not-a-directory")
	os.WriteFile(blocker, nil, 0o600)
	opts.EvidenceOut = filepath.Join(blocker, "evidence.json")

	err := Run(c, contractPath, opts)
	var committed *CommittedError
	if !errors.As(err, &committed) {
		t.Fatalf("run: %v, want a CommittedError", err)
	}
	st := committed.State
	if st.Data != DataCommitted || st.Checkpoint != CheckpointPublished || st.Evidence != EvidenceFailed ||
		!st.RowsMustNotBeResent {
		t.Fatalf("state %+v", st)
	}
	if !strings.Contains(err.Error(), "committed its data") || !strings.Contains(err.Error(), "evidence retry") {
		t.Errorf("the error does not tell the caller what to do: %v", err)
	}

	// run.json: the data outcome and the committed state.
	var rm runManifest
	readJSON(t, filepath.Join(st.RunDir, "run.json"), &rm)
	if rm.Outcome != "succeeded" || rm.Delivery == nil || rm.Delivery.Data != DataCommitted ||
		!rm.Delivery.RowsMustNotBeResent {
		t.Fatalf("run.json outcome %q delivery %+v", rm.Outcome, rm.Delivery)
	}
	// run-state.json: the evidence failure, and the guidance.
	onDisk, err := LoadRunState(st.RunDir)
	if err != nil || onDisk.Evidence != EvidenceFailed || !onDisk.RowsMustNotBeResent ||
		!strings.Contains(onDisk.Guidance, "Do not run this window again") {
		t.Fatalf("run-state.json %+v, %v", onDisk, err)
	}
	// Metrics, from what was persisted.
	for _, line := range []string{
		`artio_run_last_data_committed{pipeline="` + c.Name + `"} 1`,
		`artio_run_last_succeeded{pipeline="` + c.Name + `"} 0`,
		`artio_run_last_stage_state{pipeline="` + c.Name + `",stage="evidence",state="failed"} 1`,
		`artio_run_last_stage_state{pipeline="` + c.Name + `",stage="checkpoint",state="published"} 1`,
	} {
		if !strings.Contains(reg.String(), line+"\n") {
			t.Errorf("missing %q in\n%s", line, reg.String())
		}
	}
	landed := countLines(t, applied)
	if landed != 1 {
		t.Fatalf("the destination holds %d batches, want 1", landed)
	}

	// Retry the evidence alone, somewhere that exists.
	retried := filepath.Join(dir, "evidence.json")
	got, err := RetryEvidence(RetryOptions{
		Run: st.RunID, StateDir: opts.StateDir, ContractPath: contractPath,
		Load:        func(string) (*contract.Contract, error) { return c, nil },
		EvidenceOut: retried, Log: slog.New(slog.NewTextHandler(io.Discard, nil)),
	})
	if err != nil {
		t.Fatalf("evidence retry: %v", err)
	}
	if got.Evidence != EvidenceDelivered || got.EvidenceAttempts != 2 || got.EvidencePath != retried {
		t.Fatalf("state after retry %+v", got)
	}
	var bundle governance.Bundle
	readJSON(t, retried, &bundle)
	if bundle.NativeRunID != st.RunID || bundle.Delivery == nil || bundle.Delivery.Data != DataCommitted ||
		!bundle.Delivery.RowsMustNotBeResent || len(bundle.DatasetVersions) != 1 {
		t.Fatalf("retried bundle: run %q delivery %+v versions %d", bundle.NativeRunID, bundle.Delivery, len(bundle.DatasetVersions))
	}
	if countLines(t, applied) != landed {
		t.Fatal("the evidence retry moved data")
	}
	prom, err := os.ReadFile(filepath.Join(st.RunDir, "metrics.prom"))
	if err != nil {
		t.Fatal(err)
	}
	for _, line := range []string{
		`artio_run_last_succeeded{pipeline="` + c.Name + `"} 1`,
		`artio_run_last_data_committed{pipeline="` + c.Name + `"} 1`,
		`artio_run_last_stage_state{pipeline="` + c.Name + `",stage="evidence",state="delivered"} 1`,
	} {
		if !strings.Contains(string(prom), line+"\n") {
			t.Errorf("metrics.prom after retry is missing %q", line)
		}
	}

	// A contract that changed since is not the one the run used.
	edited := filepath.Join(dir, "edited.yaml")
	os.WriteFile(edited, []byte("contract: 1\n# edited\n"), 0o640)
	if _, err := RetryEvidence(RetryOptions{Run: st.RunDir, ContractPath: edited,
		Load: func(string) (*contract.Contract, error) { return c, nil }, EvidenceOut: retried,
	}); err == nil || !strings.Contains(err.Error(), "not the contract") {
		t.Fatalf("retry with a different contract: %v", err)
	}
}

// A run that failed before any destination was asked says so, and that a
// retry is safe.
func TestAFailureBeforeDeliveryIsSafeToRetry(t *testing.T) {
	dir, opts, c, contractPath := committedRunFixture(t)
	os.WriteFile(filepath.Join(opts.BinDir, "artio-extract"), []byte("#!/bin/sh\nexit 3\n"), 0o750)
	_ = dir
	err := Run(c, contractPath, opts)
	var committed *CommittedError
	if err == nil || errors.As(err, &committed) {
		t.Fatalf("run: %v", err)
	}
	runs, _ := runNames(filepath.Join(opts.StateDir, c.Name))
	st, lerr := LoadRunState(filepath.Join(opts.StateDir, c.Name, "runs", runs[len(runs)-1]))
	if lerr != nil || st.Data != DataNotCommitted || st.RowsMustNotBeResent {
		t.Fatalf("state %+v, %v", st, lerr)
	}
}

// ── fixtures ─────────────────────────────────────────────────────────────

// committedRunFixture is an extract-transfer-ingest contract over the fake
// tools, with an Orchestra context so evidence is asked for.
func committedRunFixture(t *testing.T) (string, Options, *contract.Contract, string) {
	t.Helper()
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	c := testContract(contract.FlowExtractTransferIngest, filepath.Join(dir, "in.parquet"))
	c.Extract.WatermarkColumn = "updated_at"
	contractPath := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	return dir, Options{
		StateDir: filepath.Join(dir, "state"), BinDir: binDir,
		Log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		Metrics: metrics.NewRegistry(),
		Orchestra: &governance.Context{
			TenantID: "xogta", ProjectID: "finance", DatasetID: "raw.customer",
			CorrelationID: "correlation-1", EnvironmentID: "onprem-prod",
			IdentityAuditHandle: "sha256:identity", ComponentVersion: "0.1.0",
			ContainerImageDigest: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
			DefinitionVersion:    "git:abc123",
		},
	}, c, contractPath
}

// noSymlinks stands in for a filesystem without symbolic links.
func noSymlinks(t *testing.T) {
	t.Helper()
	saved := symlink
	symlink = func(string, string) error { return errors.New("symlinks not supported") }
	t.Cleanup(func() { symlink = saved })
}

func readJSON(t *testing.T, path string, v any) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, v); err != nil {
		t.Fatalf("%s: %v", path, err)
	}
}

func lines(t *testing.T, path string) []string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" {
		return nil
	}
	return strings.Split(trimmed, "\n")
}

// Under Artio Orchestra, run-state.json names the dispatch attempt that
// started the run (correlation_id and attempt_id, with the schedule
// instance), copied from the execution context, so Orchestra matches the
// file to its attempt directly. A standalone run records none of them.
func TestRunStateNamesTheOrchestraAttempt(t *testing.T) {
	_, opts, c, contractPath := committedRunFixture(t)
	opts.Orchestra.AttemptID = "attempt-7"
	opts.Orchestra.ScheduleInstanceID = "instance-3"
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatal(err)
	}
	runs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*", "run-state.json"))
	if len(runs) != 1 {
		t.Fatalf("run-state files %v", runs)
	}
	var st map[string]any
	readJSON(t, runs[0], &st)
	if st["correlation_id"] != "correlation-1" || st["attempt_id"] != "attempt-7" ||
		st["schedule_instance_id"] != "instance-3" || st["run_id"] == "" {
		t.Fatalf("run-state.json %v", st)
	}

	_, alone, c2, path2 := committedRunFixture(t)
	alone.Orchestra = nil
	if err := Run(c2, path2, alone); err != nil {
		t.Fatal(err)
	}
	runs, _ = filepath.Glob(filepath.Join(alone.StateDir, c2.Name, "runs", "*", "run-state.json"))
	if len(runs) != 1 {
		t.Fatalf("run-state files %v", runs)
	}
	st = nil
	readJSON(t, runs[0], &st)
	for _, k := range []string{"correlation_id", "attempt_id", "schedule_instance_id"} {
		if _, ok := st[k]; ok {
			t.Errorf("a standalone run recorded %s: %v", k, st)
		}
	}
}
