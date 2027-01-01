package runner

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// supplied is one run of a flow with no extract step over a file whose
// manifest states rows, and what it recorded.
func supplied(t *testing.T, c *contract.Contract, opts Options, contractPath, manifest string) (runManifest, error) {
	t.Helper()
	if err := os.WriteFile(c.Source.Path+".manifest.json", []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	err := Run(c, contractPath, opts)
	names, lerr := runNames(filepath.Join(opts.StateDir, c.Name))
	if lerr != nil || len(names) == 0 {
		t.Fatalf("no run recorded: %v", lerr)
	}
	rm, rerr := readRunManifest(filepath.Join(opts.StateDir, c.Name, "runs", names[len(names)-1]))
	if rerr != nil {
		t.Fatal(rerr)
	}
	return *rm, err
}

func suppliedFixture(t *testing.T, flow string, rules ...contract.Rule) (*contract.Contract, Options, string) {
	t.Helper()
	dir, opts, _, contractPath := committedRunFixture(t)
	c := testContract(flow, filepath.Join(dir, "in.parquet"))
	c.DQ.Rules = rules
	return c, opts, contractPath
}

func stepNames(rm runManifest) []string {
	var out []string
	for _, s := range rm.Steps {
		out = append(out, s.Name)
	}
	return out
}

func rule(check string, value float64, onFail string) contract.Rule {
	return contract.Rule{Check: check, Value: &value, OnFail: onFail}
}

// A file somebody else delivered is held to the contract's row-count rules,
// before it is transferred or loaded, and the verdict is in run.json.
func TestSuppliedFilesAreHeldToTheRowCountRules(t *testing.T) {
	needsShell(t)
	for _, flow := range []string{contract.FlowIngestOnly, contract.FlowTransferIngest} {
		t.Run(flow, func(t *testing.T) {
			c, opts, path := suppliedFixture(t, flow, rule("row_count_min", 10, "fail"))

			rm, err := supplied(t, c, opts, path, `{"output":{"rows":0}}`)
			if err == nil || !strings.Contains(err.Error(), "row_count_min failed") {
				t.Fatalf("0 rows against a minimum of 10: err = %v", err)
			}
			if len(rm.DQ) != 1 || rm.DQ[0].Verdict != VerdictFail || rm.Outcome == "succeeded" {
				t.Errorf("recorded dq %+v, outcome %s", rm.DQ, rm.Outcome)
			}
			if got := stepNames(rm); len(got) != 0 {
				t.Errorf("a refused batch went on to %v", got)
			}

			rm, err = supplied(t, c, opts, path, `{"output":{"rows":12}}`)
			if err != nil {
				t.Fatal(err)
			}
			if len(rm.DQ) != 1 || rm.DQ[0].Verdict != VerdictPass || rm.InputRows == nil || *rm.InputRows != 12 {
				t.Errorf("recorded dq %+v, input_rows %v", rm.DQ, rm.InputRows)
			}
			load := rm.Steps[len(rm.Steps)-1]
			if !slices.Contains(load.Argv, "-verify-rows") {
				t.Errorf("artio-load was not asked to count the rows: %v", load.Argv)
			}
		})
	}
}

func TestSuppliedFilesAreComparedWithTheRunBefore(t *testing.T) {
	needsShell(t)
	c, opts, path := suppliedFixture(t, contract.FlowIngestOnly)

	// Runs of an earlier version recorded no count.
	old := filepath.Join(opts.StateDir, c.Name, "runs", "20260101T000000.000000000Z")
	if err := os.MkdirAll(old, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(old, "run.json"), []byte(`{"outcome":"succeeded"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := publishCheckpoint(filepath.Join(opts.StateDir, c.Name), filepath.Join("runs", filepath.Base(old))); err != nil {
		t.Fatal(err)
	}
	c.DQ.Rules = []contract.Rule{rule("row_count_delta_pct_max", 20, "fail")}
	for _, step := range []struct {
		name, manifest, verdict, reason string
		fails                           bool
	}{
		{"nothing to compare with yet", `{"output":{"rows":101}}`, VerdictNotApplicable, "no_recorded_count", false},
		{"close to the run before", `{"output":{"rows":110}}`, VerdictPass, "", false},
		{"half of it is missing", `{"output":{"rows":55}}`, VerdictFail, "", true},
		{"compared with the last good run, not the refused one", `{"output":{"rows":112}}`, VerdictPass, "", false},
	} {
		rm, err := supplied(t, c, opts, path, step.manifest)
		if (err != nil) != step.fails {
			t.Fatalf("%s: err = %v", step.name, err)
		}
		if len(rm.DQ) != 1 || rm.DQ[0].Verdict != step.verdict || rm.DQ[0].Reason != step.reason {
			t.Fatalf("%s: dq = %+v", step.name, rm.DQ)
		}
	}
}

func TestASuppliedManifestThatStatesNoCountIsRefused(t *testing.T) {
	needsShell(t)
	c, opts, path := suppliedFixture(t, contract.FlowIngestOnly, rule("row_count_min", 1, "warn"))
	rm, err := supplied(t, c, opts, path, `{"output":{"path":"x"}}`)
	if err == nil || !strings.Contains(err.Error(), "states no row count") || len(rm.Steps) != 0 {
		t.Errorf("err = %v, steps %v", err, stepNames(rm))
	}
}

func TestAFirstSuppliedRunHasNothingToCompareWith(t *testing.T) {
	needsShell(t)
	c, opts, path := suppliedFixture(t, contract.FlowIngestOnly, rule("row_count_delta_pct_max", 20, "fail"))
	rm, err := supplied(t, c, opts, path, `{"output":{"rows":5}}`)
	if err != nil || len(rm.DQ) != 1 || rm.DQ[0].Reason != "first_run" {
		t.Errorf("err = %v, dq %+v", err, rm.DQ)
	}
	// A run before it whose record is damaged is not a first run.
	c2, opts2, path2 := suppliedFixture(t, contract.FlowIngestOnly, rule("row_count_delta_pct_max", 20, "fail"))
	damaged := filepath.Join(opts2.StateDir, c2.Name, "runs", "20260101T000000.000000000Z")
	if err := os.MkdirAll(damaged, 0o750); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(damaged, "run.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := supplied(t, c2, opts2, path2, `{"output":{"rows":5}}`); err == nil {
		t.Error("a damaged earlier record passed as a first run")
	}
}

// The control file's record count holds for a delivered file as it does for
// an extracted one.
func TestTheControlFilesCountHoldsForSuppliedFiles(t *testing.T) {
	needsShell(t)
	c, opts, path := suppliedFixture(t, contract.FlowIngestOnly)
	if err := os.WriteFile(c.Source.Path, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	opts.MarkerPath = filepath.Join(filepath.Dir(c.Source.Path), "in.done")
	if err := os.WriteFile(opts.MarkerPath, []byte(`{"data_file":"in.parquet","records":500}`), 0o600); err != nil {
		t.Fatal(err)
	}
	rm, err := supplied(t, c, opts, path, `{"output":{"rows":498}}`)
	if err == nil || !strings.Contains(err.Error(), "says 500 records; the batch has 498") || len(rm.Steps) != 0 {
		t.Fatalf("err = %v, steps %v", err, stepNames(rm))
	}
	if rm.Reconciliation == nil || rm.Reconciliation.OK {
		t.Errorf("reconciliation = %+v", rm.Reconciliation)
	}
	if _, err := supplied(t, c, opts, path, `{"output":{"rows":500}}`); err != nil {
		t.Errorf("the promised count: %v", err)
	}
}
