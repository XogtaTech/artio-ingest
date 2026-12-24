package runner

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// writtenChain is what a run's extract manifest says about the run before it.
type writtenChain struct {
	Status      string `json:"status"`
	BreakReason string `json:"break_reason"`
	PrevRun     string `json:"prev_run"`
	Prev        string `json:"prev_manifest_sha256"`
}

func chainOf(t *testing.T, runDir string) writtenChain {
	t.Helper()
	var m struct {
		Chain writtenChain `json:"chain"`
	}
	readJSON(t, filepath.Join(runDir, "extract.manifest.json"), &m)
	return m.Chain
}

// runDirs is the contract's run directories, oldest first.
func runDirs(t *testing.T, opts Options, c *contract.Contract) []string {
	t.Helper()
	dir := filepath.Join(opts.StateDir, c.Name)
	names, err := runNames(dir)
	if err != nil {
		t.Fatal(err)
	}
	for i, n := range names {
		names[i] = filepath.Join(dir, "runs", n)
	}
	return names
}

// wantLinked checks that one run's manifest links to another's, byte for byte,
// and that run.json says the same.
func wantLinked(t *testing.T, runDir, prevDir string) {
	t.Helper()
	digest, err := fileSHA256(filepath.Join(prevDir, "extract.manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	want := writtenChain{Status: chainLinked, PrevRun: filepath.Base(prevDir), Prev: digest}
	if got := chainOf(t, runDir); got != want {
		t.Errorf("chain = %+v, want %+v", got, want)
	}
	rm, err := readRunManifest(runDir)
	if err != nil {
		t.Fatal(err)
	}
	if rm.Chain == nil || rm.Chain.Status != chainLinked || rm.Chain.PrevManifestSHA256 != digest {
		t.Errorf("run.json chain = %+v", rm.Chain)
	}
}

func wantBreak(t *testing.T, runDir, reason, prevRun string) {
	t.Helper()
	if got := chainOf(t, runDir); got.Status != chainBreak || got.BreakReason != reason || got.PrevRun != prevRun || got.Prev != "" {
		t.Errorf("chain = %+v, want a break: %s after %q", got, reason, prevRun)
	}
	rm, err := readRunManifest(runDir)
	if err != nil {
		t.Fatal(err)
	}
	if rm.Chain == nil || rm.Chain.Reason != reason || rm.Chain.Detail == "" {
		t.Fatalf("run.json chain = %+v, want %s and what happened", rm.Chain, reason)
	}
}

func mustRun(t *testing.T, c *contract.Contract, path string, opts Options) string {
	t.Helper()
	if err := Run(c, path, opts); err != nil {
		t.Fatal(err)
	}
	dirs := runDirs(t, opts, c)
	return dirs[len(dirs)-1]
}

func TestConsecutiveRunsAreLinked(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	one := mustRun(t, c, path, opts)
	if got := chainOf(t, one); got != (writtenChain{Status: chainFirst}) {
		t.Errorf("the first run's chain = %+v", got)
	}
	// Business dates run out of order link in the order they ran.
	opts.BusinessDate = "2026-01-02"
	two := mustRun(t, c, path, opts)
	wantLinked(t, two, one)
	opts.BusinessDate = "2026-01-01"
	three := mustRun(t, c, path, opts)
	wantLinked(t, three, two)

	prom, err := os.ReadFile(filepath.Join(three, "metrics.prom"))
	if err != nil || !strings.Contains(string(prom), `artio_run_last_chain_state{pipeline="`+c.Name+`",state="linked"} 1`) {
		t.Errorf("metrics do not say the run is linked (%v)", err)
	}
}

// A run that failed is not what the next is linked to, whether or not it got
// as far as a manifest.
func TestARetryLinksPastTheRunThatFailed(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	one := mustRun(t, c, path, opts)

	floor := 2.0 // the fake extract writes one row
	c.DQ.Rules = []contract.Rule{{Check: "row_count_min", Value: &floor}}
	if err := Run(c, path, opts); err == nil {
		t.Fatal("a refused batch succeeded")
	}
	dirs := runDirs(t, opts, c)
	wantLinked(t, dirs[1], one) // it too says what it followed
	c.DQ.Rules = nil
	wantLinked(t, mustRun(t, c, path, opts), one)
}

// The first run failed: there is still no run to link to, and it is not a
// break.
func TestARetryOfTheFirstRunIsStillTheFirst(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	floor := 2.0
	c.DQ.Rules = []contract.Rule{{Check: "row_count_min", Value: &floor}}
	if err := Run(c, path, opts); err == nil {
		t.Fatal("a refused batch succeeded")
	}
	c.DQ.Rules = nil
	if got := chainOf(t, mustRun(t, c, path, opts)); got.Status != chainFirst {
		t.Errorf("chain = %+v", got)
	}
}

// A batch one catalog missed is delivered by the next run, so its manifest is
// evidence for rows that landed: the next links to it, not past it.
func TestARunLinksToTheBatchItReplayed(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	const primary, mirror = "https://primary.example/catalog", "https://mirror.example/catalog"
	c := watermarkContract(t, dir, primary, mirror)
	path := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(path, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
	t.Setenv("TEST_APPLIED_FILE", filepath.Join(dir, "applied"))
	opts := Options{StateDir: filepath.Join(dir, "state"), BinDir: binDir, Incremental: true}

	t.Setenv("TEST_BATCH_WATERMARK", "100")
	one := mustRun(t, c, path, opts)
	t.Setenv("TEST_BATCH_WATERMARK", "200")
	t.Setenv("TEST_FAIL_CATALOG", mirror)
	if err := Run(c, path, opts); err == nil {
		t.Fatal("the mirror did not fail")
	}
	t.Setenv("TEST_FAIL_CATALOG", "")
	t.Setenv("TEST_BATCH_WATERMARK", "300")
	three := mustRun(t, c, path, opts)
	owed := runDirs(t, opts, c)[1]
	wantLinked(t, owed, one)
	wantLinked(t, three, owed)

	// The loader is told, every time, that the link is not the window's.
	for _, runDir := range runDirs(t, opts, c) {
		rm, err := readRunManifest(runDir)
		if err != nil {
			t.Fatal(err)
		}
		for _, s := range rm.Steps {
			if s.Name != "extract" && s.Name != "transfer" && !strings.Contains(strings.Join(s.Argv, " "), "-run-chain") {
				t.Errorf("%s was not given -run-chain: a window extracted again would load twice", s.Name)
			}
		}
	}
}

// An earlier manifest that is gone or altered is never taken for a first run:
// the link says which run it could not reach, why, and the digest that was
// lost when that is known.
func TestAPreviousManifestThatCannotBeLinkedToIsABreak(t *testing.T) {
	good, err := os.ReadFile(filepath.Join("testdata", "extract.manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	const run = "20260102T000000.000000000Z"
	for _, tc := range []struct {
		name, reason string
		damage       func(t *testing.T, stateDir, runDir string)
		namesRun     bool
		knowsDigest  bool
	}{
		{"gone", breakMissing, func(t *testing.T, _, runDir string) {
			os.Remove(filepath.Join(runDir, "extract.manifest.json"))
		}, true, true},
		{"its whole run gone", breakMissing, func(t *testing.T, _, runDir string) {
			os.RemoveAll(runDir)
		}, true, false},
		{"altered", breakAltered, func(t *testing.T, _, runDir string) {
			rewrite(t, filepath.Join(runDir, "extract.manifest.json"), `"rows": 2`, `"rows": 3`)
		}, true, true},
		{"altered, and run.json has no digest to compare", breakAltered, func(t *testing.T, _, runDir string) {
			rewrite(t, filepath.Join(runDir, "extract.manifest.json"), `"rows": 2`, `"rows": 3`)
			os.Remove(filepath.Join(runDir, "run.json"))
		}, true, false},
		{"nothing vouches for it", breakUnverifiable, func(t *testing.T, _, runDir string) {
			os.WriteFile(filepath.Join(runDir, "extract.manifest.json"), []byte(`{"output":{"rows":1}}`), 0o600)
			os.Remove(filepath.Join(runDir, "run.json"))
		}, true, false},
		{"the checkpoint gone beside runs that succeeded", breakCheckpoint, func(t *testing.T, stateDir, _ string) {
			os.Remove(filepath.Join(stateDir, "latest"))
		}, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			stateDir := t.TempDir()
			seedRun(t, stateDir, "20260101T000000.000000000Z", "succeeded", good)
			runDir := seedRun(t, stateDir, run, "succeeded", good)
			pointLatest(t, stateDir, run)
			before, err := fileSHA256(filepath.Join(runDir, "extract.manifest.json"))
			if err != nil {
				t.Fatal(err)
			}
			rewrite(t, filepath.Join(runDir, "run.json"), `"name":"extract"`, `"name":"extract","manifest_sha256":"`+before+`"`)
			if link := chainFrom(stateDir, "", false); link.Status != chainLinked || link.PrevManifestSHA256 != before {
				t.Fatalf("before the damage: %+v", link)
			}
			tc.damage(t, stateDir, runDir)

			want := chainRecord{Status: chainBreak, Reason: tc.reason}
			if tc.namesRun {
				want.PrevRun = run
			}
			if tc.knowsDigest {
				want.ExpectedSHA256 = before
			}
			got := chainFrom(stateDir, "", false)
			if got.Detail == "" {
				t.Error("the break does not say what happened")
			}
			if (got.FoundSHA256 != "") != (tc.reason == breakAltered || tc.reason == breakUnverifiable) {
				t.Errorf("found digest %q", got.FoundSHA256)
			}
			got.Detail, got.FoundSHA256, got.prevPath = "", "", ""
			if got != want {
				t.Errorf("link = %+v, want %+v", got, want)
			}
		})
	}
}

// The run records the break, moves its rows, and is itself linked to by the
// next: one break, not a chain that never recovers.
func TestARunGoesOnPastABreakAndTheNextLinksToIt(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	one := mustRun(t, c, path, opts)
	rewrite(t, filepath.Join(one, "extract.manifest.json"), `"rows": 1`, `"rows": 2`)
	two := mustRun(t, c, path, opts)
	wantBreak(t, two, breakAltered, filepath.Base(one))
	wantLinked(t, mustRun(t, c, path, opts), two)
}

func rewrite(t *testing.T, path, old, new string) {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(raw), old) {
		t.Fatalf("%s does not hold %q (%v)", path, old, err)
	}
	if err := os.WriteFile(path, []byte(strings.Replace(string(raw), old, new, 1)), 0o600); err != nil {
		t.Fatal(err)
	}
}

// A state directory that did not outlive the last job is empty and the
// destination is not: an earlier run happened, and the chain says it does not
// reach it.
func TestAnEmptyStateDirectoryBesideALoadedTableIsABreak(t *testing.T) {
	dir, opts, c, path := committedRunFixture(t)
	c.Destination.Catalog = contract.Catalog{Provider: "rest", URI: "https://primary.example/catalog"}
	t.Setenv("TEST_WATERMARKS_FILE", filepath.Join(dir, "watermarks"))
	t.Setenv("TEST_BATCH_WATERMARK", "100")
	opts.Incremental = true
	if got := chainOf(t, mustRun(t, c, path, opts)); got.Status != chainFirst {
		t.Fatalf("the first load's chain = %+v", got)
	}
	opts.StateDir = filepath.Join(dir, "a-new-container")
	wantBreak(t, mustRun(t, c, path, opts), breakNoLocalHistory, "")
}

// The run after an upgrade joins the chain: the manifest before it carries no
// link of its own and is linked to all the same.
func TestTheFirstRunAfterAnUpgradeLinksToAnUnlinkedManifest(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	stateDir := filepath.Join(opts.StateDir, c.Name)
	doc := "{\n  \"output\": {\n    \"rows\": 1\n  },\n  \"chain\": {\n    \"self_sha256\": \"\"\n  }\n}"
	_, self := manifestSelfHash([]byte(strings.Replace(doc, `""`, `"x"`, 1)))
	old := seedRun(t, stateDir, "20260101T000000.000000000Z", "succeeded",
		[]byte(strings.Replace(doc, `""`, `"`+self+`"`, 1)+"\n"))
	pointLatest(t, stateDir, filepath.Base(old))
	wantLinked(t, mustRun(t, c, path, opts), old)
}

// A run that found nothing to read has no manifest, and is stepped over.
func TestARunThatExtractedNothingIsSteppedOver(t *testing.T) {
	_, opts, c, path := committedRunFixture(t)
	one := mustRun(t, c, path, opts)
	stateDir := filepath.Join(opts.StateDir, c.Name)
	idle := "99990101T000000.000000000Z"
	seedRun(t, stateDir, idle, "succeeded", nil)
	pointLatest(t, stateDir, idle)
	if err := Run(c, path, opts); err != nil {
		t.Fatal(err)
	}
	wantLinked(t, runDirs(t, opts, c)[1], one)
}

// Two runs of one contract at once: neither can see the other, so both link to
// the run before them, and the next links to whichever finished last.
func TestRunsAtOnceLinkToTheSameRun(t *testing.T) {
	dir, opts, c, path := committedRunFixture(t)
	one := mustRun(t, c, path, opts)
	meet := filepath.Join(dir, "meet")
	if err := os.Mkdir(meet, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_EXTRACT_RENDEZVOUS", meet)
	var wg sync.WaitGroup
	errs := make([]error, 2)
	for i := range errs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs[i] = Run(c, path, opts)
		}()
	}
	wg.Wait()
	if err := errors.Join(errs...); err != nil {
		t.Fatal(err)
	}
	dirs := runDirs(t, opts, c)
	if len(dirs) != 3 {
		t.Fatalf("%d runs, want 3", len(dirs))
	}
	wantLinked(t, dirs[1], one)
	wantLinked(t, dirs[2], one)
	t.Setenv("TEST_EXTRACT_RENDEZVOUS", "")
	target, err := readLatest(filepath.Join(opts.StateDir, c.Name))
	if err != nil {
		t.Fatal(err)
	}
	wantLinked(t, mustRun(t, c, path, opts), filepath.Join(opts.StateDir, c.Name, target))
}

// The digest that vouches for a manifest is artio-extract's own, over the same
// bytes: testdata holds one it wrote.
func TestTheSelfHashIsArtioExtracts(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("testdata", "extract.manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	if claimed, self := manifestSelfHash(raw); claimed == "" || claimed != self {
		t.Errorf("recorded %q, recomputed %q", claimed, self)
	}
}

// Runs that finish together each publish `latest`: one of them ends up named,
// and neither is told it failed.
func TestRunsThatFinishTogetherBothPublish(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows refuses a rename over a file another run is reading; the run says so")
	}
	dir := t.TempDir()
	targets := map[string]bool{}
	var wg sync.WaitGroup
	errs := make([]error, 8)
	for i := range errs {
		target := filepath.Join("runs", "run-"+string(rune('a'+i)))
		targets[target] = true
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs[i] = publishLatest(dir, target)
		}()
	}
	wg.Wait()
	if err := errors.Join(errs...); err != nil {
		t.Fatal(err)
	}
	if got, err := readLatest(dir); err != nil || !targets[got] {
		t.Fatalf("latest = %q, %v", got, err)
	}
}
