package runner

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/killtest"
)

const (
	killPrimary = "https://primary.example/catalog"
	killMirror  = "https://mirror.example/catalog"
)

// killContract is the contract of one kind of run, in dir.
func killContract(t *testing.T, kind, dir string) (*contract.Contract, Options) {
	t.Helper()
	var c *contract.Contract
	switch kind {
	case "one destination":
		c = watermarkContract(t, dir, killPrimary)
	case "two catalogs", "an owed batch first":
		c = watermarkContract(t, dir, killPrimary, killMirror)
		c.Destination.Mirrors = []string{"s3://mirror/customer/"} // the one the second catalog reads
	case "only the load goes out":
		c = watermarkContract(t, dir, killPrimary)
		c.Run.Flow, c.Transfer = contract.FlowDirectIngest, nil
	case "the extract writes at the destination":
		c = watermarkContract(t, dir, killPrimary)
		c.Run.Flow, c.Transfer = contract.FlowDirectIngest, nil
		c.Destination.LandedPrefix = filepath.Join(dir, "landed")
	case "a mirror no catalog reads":
		c = watermarkContract(t, dir, killPrimary)
		c.Destination.Mirrors = []string{filepath.Join(dir, "mirror")}
	default:
		t.Fatalf("unknown kind %q", kind)
	}
	return c, Options{StateDir: filepath.Join(dir, "state"), BinDir: filepath.Join(dir, "bin"),
		Incremental: kind == "an owed batch first"}
}

// A run that is killed leaves a record that says whether rows may be at a
// destination, whichever step it had come to.
func TestAKilledRunSaysWhetherRowsMayBeThere(t *testing.T) {
	const kindEnv, dirEnv = "TEST_KILL_KIND", "TEST_KILL_DIR"
	if killtest.Child() {
		saveRunState, inDoubt = killtest.Save, killtest.InDoubt
		dir := os.Getenv(dirEnv)
		c, opts := killContract(t, os.Getenv(kindEnv), dir)
		if err := Run(c, filepath.Join(dir, "contract.yaml"), opts); err != nil {
			t.Fatal(err)
		}
		return
	}
	for _, kind := range []string{"one destination", "two catalogs", "an owed batch first",
		"only the load goes out", "the extract writes at the destination", "a mirror no catalog reads"} {
		t.Run(kind, func(t *testing.T) {
			var runs string
			killtest.EachStep(t, "TestAKilledRunSaysWhetherRowsMayBeThere", func(t *testing.T) ([]string, string) {
				dir := t.TempDir()
				c, opts := killContract(t, kind, dir)
				for _, d := range []string{opts.BinDir, filepath.Join(dir, "landed"), filepath.Join(dir, "mirror")} {
					if err := os.MkdirAll(d, 0o755); err != nil {
						t.Fatal(err)
					}
				}
				if err := os.WriteFile(filepath.Join(dir, "contract.yaml"), []byte("contract: 1\n"), 0o640); err != nil {
					t.Fatal(err)
				}
				t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
				t.Setenv("TEST_PARQ_BINARY", os.Args[0])
				t.Setenv("TEST_DSN", "driver-secret")
				t.Setenv("TEST_APPLIED_FILE", filepath.Join(dir, "applied"))
				t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
				t.Setenv("TEST_BATCH_WATERMARK", "100")
				installFakeTools(t, opts.BinDir)
				if kind == "an owed batch first" {
					t.Setenv("TEST_FAIL_CATALOG", killMirror)
					if err := Run(c, filepath.Join(dir, "contract.yaml"), opts); err == nil {
						t.Fatal("the run before was to leave its batch owed")
					}
					t.Setenv("TEST_FAIL_CATALOG", "")
				}
				for _, tool := range []string{"artio-extract", "artio-ship", "artio-load"} {
					script := killtest.Tool(tool, "TEST_PARQ_TOOL="+tool+" \"$TEST_PARQ_BINARY\" -test.run=TestToolProcess -- \"$@\"")
					if err := os.WriteFile(filepath.Join(opts.BinDir, tool), []byte(script), 0o750); err != nil {
						t.Fatal(err)
					}
				}
				runs = filepath.Join(opts.StateDir, c.Name, "runs")
				return []string{kindEnv + "=" + kind, dirEnv + "=" + dir}, runs
			}, func(t *testing.T, k killtest.Killed) {
				// Files that no table names are seen by nobody, and rightly
				// so: an extract to the landed prefix or to a mirror that a
				// catalog reads, and a transfer, are not among these.
				extracts := kind == "a mirror no catalog reads"
				touched := func(step string) bool {
					return (strings.HasPrefix(step, "tool artio-load") && strings.Contains(step, "-ingest-manifest")) ||
						(extracts && strings.HasPrefix(step, "tool artio-extract"))
				}
				dirs, _ := filepath.Glob(filepath.Join(runs, "*"))
				k.Check(t, func(step string) bool {
					// The batch an earlier run left owed is not this run's.
					return touched(step) && strings.Contains(step, filepath.Base(dirs[len(dirs)-1])) &&
						!strings.Contains(step, "replay.")
				}, touched)
			})
		})
	}
}

// What refuses a run before it begins leaves a record too, which says that
// nothing was committed.
func TestARunThatIsRefusedLeavesItsRecord(t *testing.T) {
	for _, tc := range []struct {
		name   string
		refuse func(t *testing.T, c *contract.Contract, opts *Options, contractPath *string)
	}{
		{"the contract file is gone", func(t *testing.T, _ *contract.Contract, _ *Options, path *string) {
			*path += ".gone"
		}},
		{"the business date is none", func(t *testing.T, _ *contract.Contract, opts *Options, _ *string) {
			opts.BusinessDate = "../../etc"
		}},
		{"the events cannot be written", func(t *testing.T, _ *contract.Contract, opts *Options, _ *string) {
			opts.EventsOut = filepath.Join(t.TempDir(), "no", "such", "directory")
		}},
		{"the proxy is malformed", func(t *testing.T, _ *contract.Contract, _ *Options, _ *string) {
			t.Setenv("HTTPS_PROXY", "http://proxy.example:port")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, opts, c, contractPath := committedRunFixture(t)
			opts.Orchestra.AttemptID = "attempt-7"
			tc.refuse(t, c, &opts, &contractPath)
			if err := Run(c, contractPath, opts); err == nil {
				t.Fatal("the run was not refused")
			}
			dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
			if len(dirs) != 1 {
				t.Fatalf("run directories %v", dirs)
			}
			st, err := LoadRunState(dirs[0])
			if err != nil || st.Data != DataNotCommitted || st.RowsMustNotBeResent || st.AttemptID != "attempt-7" {
				t.Fatalf("state %+v, %v", st, err)
			}
		})
	}
}

// Without the record that rows may be there, nothing is sent.
func TestNothingIsSentWhenTheRecordCannotBeWritten(t *testing.T) {
	dir, opts, c, contractPath := committedRunFixture(t)
	applied := filepath.Join(dir, "applied")
	t.Setenv("TEST_APPLIED_FILE", applied)
	saved := inDoubt
	t.Cleanup(func() { inDoubt = saved })
	inDoubt = func(string, RunState) error { return errors.New("no space left on device") }
	if err := Run(c, contractPath, opts); err == nil || !strings.Contains(err.Error(), "no space left") {
		t.Fatalf("run: %v", err)
	}
	if n := countLines(t, applied); n != 0 {
		t.Fatalf("%d batches were committed", n)
	}
	dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
	if st, err := LoadRunState(dirs[0]); err != nil || st.Data != DataNotCommitted {
		t.Fatalf("state %+v, %v", st, err)
	}
}

// A transfer that fails has not reached a destination's table.
func TestATransferThatFailsCommittedNothing(t *testing.T) {
	_, opts, c, contractPath := committedRunFixture(t)
	if err := os.WriteFile(filepath.Join(opts.BinDir, "artio-ship"), []byte("#!/bin/sh\nexit 3\n"), 0o750); err != nil {
		t.Fatal(err)
	}
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("the run was to fail")
	}
	dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
	if st, err := LoadRunState(dirs[0]); err != nil || st.Data != DataNotCommitted || st.RowsMustNotBeResent {
		t.Fatalf("state %+v, %v", st, err)
	}
}

// onlyItsRecord checks that a refused run left its record, which says that
// nothing was committed, and nothing else.
func onlyItsRecord(t *testing.T, stateDir string) {
	t.Helper()
	left, _ := filepath.Glob(filepath.Join(stateDir, "*", "runs", "*", "*"))
	if len(left) != 1 || filepath.Base(left[0]) != "run-state.json" {
		t.Fatalf("the refused run left %v; its record alone was to be there", left)
	}
	if st, err := LoadRunState(filepath.Dir(left[0])); err != nil || st.Data != DataNotCommitted {
		t.Fatalf("state %+v, %v", st, err)
	}
}

// A mirror that no catalog reads is read by its files, so a step that fails
// after the extract began to write them leaves the run in doubt, and the
// record names the mirror. A mirror that a catalog reads is not such a one.
func TestAFailedStepAndTheMirrors(t *testing.T) {
	for _, failing := range []string{"artio-extract", "artio-ship"} {
		for _, read := range []bool{false, true} {
			t.Run(fmt.Sprintf("%s read %v", failing, read), func(t *testing.T) {
				_, opts, c, contractPath := committedRunFixture(t)
				c.Destination.Mirrors = []string{"s3://mirror/customer/"}
				if read {
					c.Destination.CatalogsAlso = []contract.AlsoCatalog{{Name: "second", Mirror: "s3://mirror/customer",
						Catalog: contract.Catalog{Provider: "rest", URI: killMirror}}}
				}
				t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
				if err := os.WriteFile(filepath.Join(opts.BinDir, failing), []byte("#!/bin/sh\nexit 3\n"), 0o750); err != nil {
					t.Fatal(err)
				}
				if err := Run(c, contractPath, opts); err == nil {
					t.Fatal("the run was to fail")
				}
				dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
				st, err := LoadRunState(dirs[0])
				if err != nil {
					t.Fatal(err)
				}
				want := DataIncomplete
				if read {
					want = DataNotCommitted
				}
				if st.Data != want || st.RowsMustNotBeResent == read ||
					strings.Contains(st.Guidance, "s3://mirror/customer/ may hold files") == read {
					t.Fatalf("state %+v", st)
				}
			})
		}
	}
}

// Once the batch went to a loader, the record is about the batch again.
func TestAfterTheLoadTheMirrorIsNoLongerInDoubt(t *testing.T) {
	_, opts, c, contractPath := committedRunFixture(t)
	c.Destination.Mirrors = []string{"s3://mirror/customer"}
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatal(err)
	}
	dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
	if st, err := LoadRunState(dirs[0]); err != nil || st.Data != DataCommitted || len(st.FilesMayLieIn) != 0 {
		t.Fatalf("state %+v, %v", st, err)
	}
}

// A run that panics has not succeeded: its last event says so, and its record
// stays as it was before the step.
func TestARunThatPanicsHasNotSucceeded(t *testing.T) {
	dir, opts, c, contractPath := committedRunFixture(t)
	opts.EventsOut = filepath.Join(dir, "events")
	saved := inDoubt
	t.Cleanup(func() { inDoubt = saved })
	inDoubt = func(string, RunState) error { panic("a fault") }
	func() {
		defer func() {
			if recover() == nil {
				t.Fatal("the run did not panic")
			}
		}()
		_ = Run(c, contractPath, opts)
	}()
	events := lines(t, opts.EventsOut)
	if last := events[len(events)-1]; !strings.Contains(last, "FAILED") {
		t.Fatalf("the last event is %s", last)
	}
	dirs, _ := filepath.Glob(filepath.Join(opts.StateDir, c.Name, "runs", "*"))
	if st, err := LoadRunState(dirs[0]); err != nil || st.Data != DataNotCommitted {
		t.Fatalf("state %+v, %v", st, err)
	}
}
