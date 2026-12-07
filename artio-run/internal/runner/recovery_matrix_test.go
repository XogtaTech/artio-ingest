package runner

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// Where a run can fail, and what each failure is allowed to leave behind.
//
// The individual recoveries are tested where they live. What this adds is the
// second question, which is the one that was never asked in one place: after a
// failure, is the pipeline allowed to go and get a *new* window? Every wrong
// answer to that is a data bug rather than an availability one. Extracting on
// top of an unfinished delivery duplicates rows; refusing to extract after a
// clean rejection wedges a pipeline that has nothing wrong with it.
//
// So each row asserts both axes: what the destinations hold, and whether a
// fresh extraction happened. Holding them together is the point — either alone
// can look right while the pair is wrong.
//
// The four points are the ones a delivery actually passes through:
//
//	before admission          the batch was extracted and a check refused it
//	during delivery           some destinations have it and some do not
//	after commit, before ack   the catalog has it and the caller was told it failed
//	during recovery            the replay of an owed batch failed too
func TestTheRecoveryMatrix(t *testing.T) {
	for _, tc := range []struct {
		name string
		// inject sets the environment for the second run, which is the one
		// that has to recover from what the first left behind.
		inject func(t *testing.T, primary, mirror string)
		// failFirst is what the first run is told to fail at, if anything.
		failCatalog, commitThenFail string
		// dqFloor rejects the batch before admission when above the row count
		// the fake extract produces.
		dqFloor float64

		wantSecondRunFails bool
		// wantFreshExtract is whether the second run may go and get a new
		// window. This is the axis the individual tests did not assert.
		wantFreshExtract bool
		// wantLevel is whether every destination ends holding the same batches.
		//
		// Without it the data axis was "no destination holds a batch twice",
		// which a destination holding *nothing* satisfies perfectly. A mirror
		// that silently dropped every batch passed all four rows of this matrix;
		// only the companion test below noticed, and it covers one scenario. An
		// assertion that a broken destination can satisfy by doing nothing is
		// not an assertion about delivery.
		wantLevel bool
		why       string
	}{
		{
			name:    "before admission: a check refuses the batch",
			dqFloor: 2, // the fake extract writes one row
			// Nothing was ever cleared for delivery, so there is nothing owed
			// and nothing to replay. The second run is free to extract again —
			// and must, because the window was never delivered. It fails the
			// same check, which is correct: the data is still wrong.
			wantSecondRunFails: true,
			wantFreshExtract:   true,
			wantLevel:          true, // both hold nothing, which is the same nothing
			why: "a rejected batch is not a pending delivery, so recovery has nothing to do " +
				"and the next window is fair game",
		},
		{
			name:        "during delivery: a mirror never received it",
			failCatalog: "mirror",
			// The primary holds the batch and the mirror does not. The owed
			// batch must be re-offered before anything new is read.
			wantSecondRunFails: false,
			wantFreshExtract:   true,
			wantLevel:          true,
			why: "the owed batch is replayed first; once every destination agrees, the next " +
				"window is safe to extract",
		},
		{
			name:               "after commit, before acknowledgment",
			commitThenFail:     "primary",
			wantSecondRunFails: false,
			wantFreshExtract:   true,
			wantLevel:          true,
			why: "the batch landed and the answer was lost, so the retry offers it again and the " +
				"guard makes that a no-op — the row count is the test, not the exit code",
		},
		{
			name:        "during recovery: the replay fails too",
			failCatalog: "mirror",
			inject: func(t *testing.T, primary, mirror string) {
				// Still unreachable when the replay is attempted.
				t.Setenv("TEST_FAIL_CATALOG", mirror)
			},
			wantSecondRunFails: true,
			wantFreshExtract:   false,
			// The one row where the destinations legitimately differ: the
			// primary holds the batch and the mirror is still unreachable, which
			// is the state the run refused to build on.
			wantLevel: false,
			why: "a failed replay leaves the delivery still owed; extracting a new window on top " +
				"of it is what duplicates rows",
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			binDir := filepath.Join(dir, "bin")
			if err := os.MkdirAll(binDir, 0o755); err != nil {
				t.Fatal(err)
			}
			installFakeTools(t, binDir)

			const (
				primary = "https://primary.example/catalog"
				mirror  = "https://mirror.example/catalog"
			)
			applied := filepath.Join(dir, "applied")
			trace := filepath.Join(dir, "ingests")
			extracts := filepath.Join(dir, "extracts")

			c := watermarkContract(t, dir, primary, mirror)
			if tc.dqFloor > 0 {
				floor := tc.dqFloor
				c.DQ.Rules = append(c.DQ.Rules, contract.Rule{Check: "row_count_min", Value: &floor})
			}
			contractPath := filepath.Join(dir, "contract.yaml")
			if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
				t.Fatal(err)
			}
			t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
			t.Setenv("TEST_PARQ_BINARY", os.Args[0])
			t.Setenv("TEST_DSN", "driver-secret")
			t.Setenv("TEST_APPLIED_FILE", applied)
			t.Setenv("TEST_INGEST_TRACE_OUT", trace)
			t.Setenv("TEST_EXTRACT_TRACE_OUT", extracts)
			t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
			t.Setenv("TEST_BATCH_WATERMARK", "100")

			opts := Options{StateDir: filepath.Join(dir, "state"), BinDir: binDir, Incremental: true}

			// ── the run that fails ───────────────────────────────────
			t.Setenv("TEST_FAIL_CATALOG", uriFor(tc.failCatalog, primary, mirror))
			t.Setenv("TEST_COMMIT_THEN_FAIL", uriFor(tc.commitThenFail, primary, mirror))
			if err := Run(c, contractPath, opts); err == nil {
				t.Fatal("the first run was supposed to fail")
			}
			extractsAfterFirst := countLines(t, extracts)

			// ── the run that has to recover ──────────────────────────
			t.Setenv("TEST_FAIL_CATALOG", "")
			t.Setenv("TEST_COMMIT_THEN_FAIL", "")
			t.Setenv("TEST_BATCH_WATERMARK", "200")
			if tc.inject != nil {
				tc.inject(t, primary, mirror)
			}
			err := Run(c, contractPath, opts)

			if tc.wantSecondRunFails && err == nil {
				t.Errorf("the recovering run succeeded; %s", tc.why)
			}
			if !tc.wantSecondRunFails && err != nil {
				t.Errorf("the recovering run failed: %v — %s", err, tc.why)
			}

			// Axis one: what the destinations hold. A batch may be offered any
			// number of times; it may land exactly once. And every destination
			// must end where the scenario says it should — equal to the others,
			// or deliberately behind.
			held := appliedBatches(t, applied)
			for uri, batches := range held {
				seen := map[string]int{}
				for _, b := range batches {
					seen[b]++
				}
				for batch, n := range seen {
					if n > 1 {
						t.Errorf("%s holds %s %d times — the guard did not hold", uri, batch, n)
					}
				}
			}
			level := sameBatches(held[primary], held[mirror])
			if level != tc.wantLevel {
				t.Errorf("the destinations level = %v, want %v — primary holds %v, mirror holds %v. %s",
					level, tc.wantLevel, held[primary], held[mirror], tc.why)
			}

			// Axis two: was a new window read?
			fresh := countLines(t, extracts) > extractsAfterFirst
			if fresh != tc.wantFreshExtract {
				t.Errorf("fresh extraction after the failure = %v, want %v — %s",
					fresh, tc.wantFreshExtract, tc.why)
			}
		})
	}
}

// A delivery that is owed reaches every destination before a new window does,
// and reaches each of them once.
//
// The matrix above asserts that no destination holds a batch twice. This
// asserts the other half of the same property: after recovery every
// destination holds it at all. A recovery that skipped a mirror would satisfy
// "not twice" perfectly.
func TestAfterRecoveryEveryDestinationHoldsTheOwedBatchExactlyOnce(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const (
		primary = "https://primary.example/catalog"
		mirror  = "https://mirror.example/catalog"
	)
	applied := filepath.Join(dir, "applied")
	c := watermarkContract(t, dir, primary, mirror)
	contractPath := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	t.Setenv("TEST_APPLIED_FILE", applied)
	t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
	t.Setenv("TEST_BATCH_WATERMARK", "100")

	opts := Options{StateDir: filepath.Join(dir, "state"), BinDir: binDir, Incremental: true}

	t.Setenv("TEST_FAIL_CATALOG", mirror)
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("the first run was supposed to fail at the mirror")
	}
	owed := onlyBatch(t, applied, primary)

	t.Setenv("TEST_FAIL_CATALOG", "")
	t.Setenv("TEST_BATCH_WATERMARK", "200")
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatalf("the recovering run failed: %v", err)
	}

	held := appliedBatches(t, applied)
	for _, uri := range []string{primary, mirror} {
		n := 0
		for _, b := range held[uri] {
			if b == owed {
				n++
			}
		}
		if n != 1 {
			t.Errorf("%s holds the owed batch %d times, want exactly 1 (batches: %v)",
				uri, n, held[uri])
		}
	}
}

// sameBatches reports whether two destinations hold the same set.
//
// Order does not matter and duplicates are caught separately; what this asks is
// whether the same work reached both.
func sameBatches(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	set := map[string]int{}
	for _, x := range a {
		set[x]++
	}
	for _, x := range b {
		set[x]--
		if set[x] < 0 {
			return false
		}
	}

	return true
}

func uriFor(which, primary, mirror string) string {
	switch which {
	case "primary":
		return primary
	case "mirror":
		return mirror
	}

	return ""
}

// appliedBatches is what each catalog committed, in order.
func appliedBatches(t *testing.T, path string) map[string][]string {
	t.Helper()
	out := map[string][]string{}
	data, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		uri, manifest, ok := strings.Cut(strings.TrimSpace(line), " ")
		if ok {
			out[uri] = append(out[uri], manifest)
		}
	}

	return out
}

// onlyBatch is the single batch a catalog holds, and fails if it holds another
// number — a fixture that has drifted proves nothing.
func onlyBatch(t *testing.T, path, uri string) string {
	t.Helper()
	got := appliedBatches(t, path)[uri]
	if len(got) != 1 {
		t.Fatalf("%s holds %d batches, want 1: %v", uri, len(got), got)
	}

	return got[0]
}

func countLines(t *testing.T, path string) int {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	trimmed := strings.TrimSpace(string(data))
	if trimmed == "" {
		return 0
	}

	return len(strings.Split(trimmed, "\n"))
}

var _ = fmt.Sprint
var _ = sort.Strings
