package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// A window committed to the destination and missed by a mirror has to be
// replayed, not skipped.
//
// The watermark moved onto the destination table so that any machine could
// ask where a contract had got to. A contract with mirrors has more than one
// destination, and the primary is not all of them: when the primary commits
// and a mirror does not, the primary's table says the window is done and the
// mirror has never seen it. Reading the primary alone advances the next
// extraction past a window one destination is still missing, and no later run
// goes back for it — the replay guard only refuses work it is offered, and
// this work is never offered again.
//
// The local manifest chain did not have this problem, by accident rather than
// design: it advances only after a wholly successful run, so a failed fan-out
// left it where it was and the retry replayed the window. Moving the fact to
// the table lost that, and this is what puts it back.
func TestDisagreementAfterAReplayStopsTheRun(t *testing.T) {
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

	// The primary has committed through 200; the mirror is still at 100,
	// which is the state a failed fan-out leaves behind.
	t.Setenv("TEST_WATERMARKS", primary+"=200,"+mirror+"=100")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary, mirror)
	got, err := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))

	if value := flagValue(got, "-since-watermark-value"); value == "200" {
		t.Fatal("the next extraction would start after 200, the window the mirror never received; " +
			"it is lost, because nothing offers it again")
	}
	// Nor is it enough to fall back to the manifest chain and extract a wider
	// window: that re-reads rows the primary already holds, and a wider window
	// is a different batch, so the replay guard admits it and they land twice.
	// By the time this is reached the batch that was owed has been replayed;
	// still disagreeing is a state to stop on.
	if err == nil {
		t.Fatalf("with the destinations disagreeing after a replay, the run continued: %q", got)
	}
	if !strings.Contains(err.Error(), "same watermark") {
		t.Errorf("error does not say what is wrong: %v", err)
	}
}

// When every destination has the same window, the table is the answer — which
// is the whole point of putting it there.
func TestAgreementAcrossDestinationsIsTheWatermark(t *testing.T) {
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
	t.Setenv("TEST_WATERMARKS", primary+"=200,"+mirror+"=200")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary, mirror)
	got, err := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))
	if err != nil {
		t.Fatal(err)
	}
	if v := flagValue(got, "-since-watermark-value"); v != "200" {
		t.Errorf("since-watermark-value = %q, want 200 — every destination has it", v)
	}
	if col := flagValue(got, "-since-watermark-column"); col != "updated_at" {
		t.Errorf("since-watermark-column = %q", col)
	}
}

// A contract with one destination is unaffected: agreement is trivial.
func TestASingleDestinationStillReadsItsTable(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const primary = "https://primary.example/catalog"
	t.Setenv("TEST_WATERMARKS", primary+"=200")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary)
	got, err := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))
	if err != nil {
		t.Fatal(err)
	}
	if v := flagValue(got, "-since-watermark-value"); v != "200" {
		t.Errorf("since-watermark-value = %q, want 200", v)
	}
}

// A destination table that is not there holds nothing, so the run reads from
// the beginning — even with local history from an earlier load. Continuing
// from that history after the table was dropped loaded only the rows past an
// old watermark into a new, empty table, and reported success.
func TestADroppedDestinationIsAFirstRunNotAContinuation(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const primary = "https://primary.example/catalog"
	t.Setenv("TEST_WATERMARKS", primary+"=ABSENT")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary)
	state := filepath.Join(dir, "state", c.Name)
	old := filepath.Join(state, "runs", "old")
	if err := os.MkdirAll(old, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(old, "extract.manifest.json"), []byte(`{}`), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join("runs", "old"), filepath.Join(state, "latest")); err != nil {
		t.Fatal(err)
	}

	got, err := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(state, "runs", "now"))
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 0 {
		t.Fatalf("with no destination table the run continued from local history: %q", got)
	}
}

// A table that exists but records no watermark — loaded by a release that did
// not write one — still continues from the local history, as before.
func TestATableWithoutAWatermarkStillContinuesFromHistory(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const primary = "https://primary.example/catalog"
	t.Setenv("TEST_WATERMARKS", "")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary)
	state := filepath.Join(dir, "state", c.Name)
	old := filepath.Join(state, "runs", "old")
	if err := os.MkdirAll(old, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(old, "extract.manifest.json"), []byte(`{}`), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join("runs", "old"), filepath.Join(state, "latest")); err != nil {
		t.Fatal(err)
	}

	got, err := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(state, "runs", "now"))
	if err != nil {
		t.Fatal(err)
	}
	if flagValue(got, "-since-manifest") == "" {
		t.Fatalf("a table with no recorded watermark no longer continues from history: %q", got)
	}
}

// watermarkContract is an incremental contract writing to the primary and to
// every further catalog named.
func watermarkContract(t *testing.T, dir, primary string, mirrors ...string) *contract.Contract {
	t.Helper()
	c := testContract(contract.FlowExtractTransferIngest, filepath.Join(dir, "in.parquet"))
	c.Name = "watermarked"
	c.Extract.WatermarkColumn = "updated_at"
	c.Destination.Catalog = contract.Catalog{Provider: "rest", URI: primary}
	for i, m := range mirrors {
		c.Destination.CatalogsAlso = append(c.Destination.CatalogsAlso, contract.AlsoCatalog{
			Name:    "mirror" + string(rune('a'+i)),
			Mirror:  "s3://mirror/customer",
			Catalog: contract.Catalog{Provider: "rest", URI: m},
		})
	}

	return c
}

// The batch a mirror never received is re-offered on the next run, before any
// new window is extracted.
//
// This is the reviewer's scenario end to end: a run commits to the primary and
// fails at the mirror, leaving the primary at 200 and the mirror at 100. The
// retry must hand the mirror the same batch — the same input manifest, the
// same files — and not extract a window starting at 100, which would re-read
// everything the primary already holds and, being a different batch, get past
// the replay guard and land twice.
//
// The primary is offered the batch again too. That is deliberate: the guard is
// keyed on the batch, so a destination that has it does nothing, and asking is
// how a run finds out which destinations are actually behind without keeping a
// separate record of who acknowledged what.
func TestTheUnfinishedBatchIsReplayedBeforeTheNextWindow(t *testing.T) {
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
	stateDir := filepath.Join(dir, "state")
	watermarks := filepath.Join(dir, "watermarks")
	trace := filepath.Join(dir, "ingests")

	c := watermarkContract(t, dir, primary, mirror)
	contractPath := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	fingerprint := c.Fingerprint()
	t.Setenv("TEST_PARQ_FINGERPRINT", fingerprint)
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	t.Setenv("TEST_WATERMARKS_FILE", watermarks)
	t.Setenv("TEST_INGEST_TRACE_OUT", trace)

	opts := Options{StateDir: stateDir, BinDir: binDir, Incremental: true}

	// Run one: the primary commits the window ending at 200, the mirror is
	// unreachable, and the run fails with the fan-out half done.
	t.Setenv("TEST_BATCH_WATERMARK", "200")
	t.Setenv("TEST_FAIL_CATALOG", mirror)
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("run one succeeded; it was supposed to fail at the mirror")
	}
	if got := fakeWatermark(mirror); got != "" {
		t.Fatalf("the mirror committed something: %q", got)
	}
	first := ingestsFor(t, trace, primary)
	if len(first) != 1 {
		t.Fatalf("the primary was offered %d batches in run one, want 1", len(first))
	}
	if err := os.Remove(trace); err != nil {
		t.Fatal(err)
	}

	// Run two: the mirror is reachable again. Before extracting anything it
	// has to be handed run one's batch.
	t.Setenv("TEST_FAIL_CATALOG", "")
	t.Setenv("TEST_BATCH_WATERMARK", "300")
	if err := Run(c, contractPath, opts); err != nil {
		t.Fatalf("run two: %v", err)
	}

	replayed := ingestsFor(t, trace, mirror)
	if len(replayed) == 0 {
		t.Fatal("the mirror was offered nothing in run two")
	}
	if replayed[0] != first[0] {
		t.Errorf("the mirror's first batch in run two is %s, not run one's %s — the window it "+
			"missed was never re-offered", replayed[0], first[0])
	}
	// And the primary was not handed a window that overlaps what it holds: its
	// first offer is the replay of the batch it already has, not a fresh
	// extract starting from the mirror's 100.
	again := ingestsFor(t, trace, primary)
	if len(again) == 0 || again[0] != first[0] {
		t.Errorf("the primary's first batch in run two is %v, not the replay of %s; a new window "+
			"here re-reads rows it already holds", again, first[0])
	}
}

// ingestsFor is the input manifests offered to one catalog, in order.
func ingestsFor(t *testing.T, trace, uri string) []string {
	t.Helper()
	data, err := os.ReadFile(trace)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		got, manifest, ok := strings.Cut(strings.TrimSpace(line), " ")
		if ok && got == uri {
			out = append(out, manifest)
		}
	}

	return out
}

// A batch that never passed its checks is not a batch awaiting delivery.
//
// The replay looks for work the last run left owed. "Owed" has to mean the
// batch was cleared to be delivered and then wasn't — not merely that a run
// got as far as writing an extract manifest. A run that extracted rows and
// then failed reconciliation, drift or DQ wrote a manifest too, and ingestion
// was never called for it precisely because it was rejected. Offering that
// manifest to artio-load on the next run would deliver, through the recovery
// path, exactly the batch the checks refused — and the refusal would look like
// it had held, because the new extraction fails the same check straight after.
func TestARejectedBatchIsNotReplayed(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const primary = "https://primary.example/catalog"
	trace := filepath.Join(dir, "ingests")

	c := watermarkContract(t, dir, primary)
	// The extract writes one row; the contract will not accept fewer than two.
	min := 2.0
	c.DQ.Rules = append(c.DQ.Rules, contract.Rule{Check: "row_count_min", Value: &min})

	contractPath := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	fingerprint := c.Fingerprint()
	t.Setenv("TEST_PARQ_FINGERPRINT", fingerprint)
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_DSN", "driver-secret")
	t.Setenv("TEST_INGEST_TRACE_OUT", trace)

	opts := Options{StateDir: filepath.Join(dir, "state"), BinDir: binDir, Incremental: true}

	// Run one: extraction succeeds, DQ rejects it, ingestion is never reached.
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("run one succeeded; row_count_min should have rejected a single row")
	}
	if _, err := os.Stat(trace); err == nil {
		t.Fatal("run one called artio-load; a rejected batch was never cleared for delivery")
	}

	// Run two: the same rejection, and nothing offered to the loader in the
	// meantime. The recovery path must not carry the rejected batch past the
	// check that refused it.
	if err := Run(c, contractPath, opts); err == nil {
		t.Fatal("run two succeeded")
	}
	if _, err := os.Stat(trace); err == nil {
		data, _ := os.ReadFile(trace)
		t.Fatalf("the rejected batch was offered to artio-load by the replay:\n%s", data)
	}
}
