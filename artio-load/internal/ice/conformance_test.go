package ice

import (
	"context"
	"fmt"
	"os"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	icecatalog "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/hadoop"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"

	"github.com/xogtatech/artio-ingest/artio-load/internal/catalogprofile"
)

// Re-running the experiments the capability table was written from.
//
// catalogprofile.Of says what each catalog can be asked to do, and two of its
// entries are not derivable from anything — they were found by committing
// against a live Unity workspace and reading the error. A claim of that kind
// decays: the provider changes, the note stays, and the platform goes on
// working around a restriction that was lifted. The date in the table is a
// warning, not a defence.
//
// This is the defence. Each capability has a probe that performs the operation
// and reports what the catalog did, so the belief can be checked against the
// catalog rather than against a comment. The local Hadoop catalog is always
// available and answers for the permissive default; the named providers answer
// when the environment can reach them, and are listed as unverified when it
// cannot — which is itself the useful output, because "we have never rechecked
// Unity from CI" is a fact worth seeing.
//
// To check a real catalog:
//
//	ARTIO_CONFORMANCE_PROVIDER=unity \
//	ARTIO_CONFORMANCE_URI=https://…/api/2.1/unity-catalog/iceberg \
//	ARTIO_CONFORMANCE_TABLE=main.artio_conformance \
//	ARTIO_CONFORMANCE_PROPS='token=…,warehouse=…' \
//	go test ./internal/ice -run Conformance -v

// probe is one capability's experiment: it does the thing and says whether the
// catalog allowed it.
type probe func(t *testing.T, h *Handle, file string) (bool, error)

func probes() map[catalogprofile.Capability]probe {
	return map[catalogprofile.Capability]probe{
		// Two snapshots in one update: a removal and an addition committed
		// together, which is what a partition replacement is. MergeDelete with
		// the split disabled produces exactly that request.
		catalogprofile.MultipleSnapshotsPerCommit: func(t *testing.T, h *Handle, file string) (bool, error) {
			t.Helper()
			h.oneSnapshotPerCommit = false
			filter, err := h.PartitionEqual("day", "d1")
			if err != nil {
				// Unpartitioned fixture: any always-true removal will do, and
				// what is being probed is the shape of the request.
				filter = iceberg.AlwaysTrue{}
			}
			shape, err := h.MergeDelete(context.Background(), filter, []string{file},
				map[string]string{"artio-load.conformance": "multiple-snapshots"})
			if err != nil {
				return false, err
			}
			if shape != CommitAtomic {
				return false, fmt.Errorf("the probe did not send one update: shape %s", shape)
			}

			return true, nil
		},

		// The default name mapping: iceberg-go writes
		// schema.name-mapping.default whenever a table has none, so this probe
		// is an ordinary append with that write left switched on.
		catalogprofile.AcceptsNameMapping: func(t *testing.T, h *Handle, file string) (bool, error) {
			t.Helper()
			was := table.SuppressDefaultNameMapping
			table.SuppressDefaultNameMapping = false
			defer func() { table.SuppressDefaultNameMapping = was }()

			if err := h.AppendFiles(context.Background(), []string{file},
				map[string]string{"artio-load.conformance": "name-mapping"}); err != nil {
				return false, err
			}
			if err := h.Reload(context.Background()); err != nil {
				return false, err
			}
			// Accepted the commit but dropped the property: the catalog has
			// not refused, and it has not kept it either. Worth telling apart,
			// because the platform's reason for omitting the mapping is that
			// Unity refuses the request — not that it ignores it.
			if h.Tbl.NameMapping() == nil {
				return false, fmt.Errorf("the commit succeeded and the table has no name mapping")
			}

			return true, nil
		},
	}
}

// conformanceTarget is a catalog to check, and the provider name whose claims
// it answers for.
type conformanceTarget struct {
	provider string
	open     func(t *testing.T) (*Handle, string)
}

func localHadoopTarget(t *testing.T) (*Handle, string) {
	t.Helper()
	ctx := context.Background()
	warehouse := t.TempDir()
	cat, err := icecatalog.Load(ctx, "conformance", iceberg.Properties{
		"type": "hadoop", "warehouse": warehouse,
	})
	if err != nil {
		t.Fatal(err)
	}
	schema := iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.String},
		iceberg.NestedField{ID: 2, Name: "day", Type: iceberg.PrimitiveTypes.String},
	)
	if err := cat.CreateNamespace(ctx, table.Identifier{"raw"}, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := cat.CreateTable(ctx, table.Identifier{"raw", "conformance"}, schema); err != nil {
		t.Fatal(err)
	}
	h, err := Open(ctx, "hadoop", "", "raw.conformance", map[string]string{"warehouse": warehouse})
	if err != nil {
		t.Fatal(err)
	}

	return h, dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})
}

// warehouseOf is where localHadoopTarget put the table, for a test that needs
// to write a second file of its own.
func warehouseOf(h *Handle) string {
	return strings.TrimSuffix(strings.TrimPrefix(h.Location(), "file://"), "/raw.db/ledger")
}

// envTarget is the catalog the environment names, when it names one.
func envTarget() (conformanceTarget, bool) {
	provider := strings.TrimSpace(os.Getenv("ARTIO_CONFORMANCE_PROVIDER"))
	ident := strings.TrimSpace(os.Getenv("ARTIO_CONFORMANCE_TABLE"))
	if provider == "" || ident == "" {
		return conformanceTarget{}, false
	}

	return conformanceTarget{provider: provider, open: func(t *testing.T) (*Handle, string) {
		t.Helper()
		props := map[string]string{}
		for _, pair := range strings.Split(os.Getenv("ARTIO_CONFORMANCE_PROPS"), ",") {
			if k, v, ok := strings.Cut(pair, "="); ok {
				props[strings.TrimSpace(k)] = strings.TrimSpace(v)
			}
		}
		catalogType, resolved, err := catalogprofile.Iceberg(provider, props)
		if err != nil {
			t.Fatal(err)
		}
		h, err := Open(context.Background(), catalogType,
			os.Getenv("ARTIO_CONFORMANCE_URI"), ident, resolved)
		if err != nil {
			t.Fatalf("open %s: %v", provider, err)
		}
		file := strings.TrimSpace(os.Getenv("ARTIO_CONFORMANCE_FILE"))
		if file == "" {
			t.Fatal("ARTIO_CONFORMANCE_FILE must name a parquet file already at the table's storage")
		}

		return h, file
	}}, true
}

func TestCatalogCapabilitiesConformance(t *testing.T) {
	targets := []conformanceTarget{{provider: "hadoop", open: localHadoopTarget}}
	if env, ok := envTarget(); ok {
		targets = append(targets, env)
	}

	checked := map[string]bool{}
	for _, target := range targets {
		checked[strings.ToLower(target.provider)] = true
		for capability, run := range probes() {
			t.Run(target.provider+"/"+string(capability), func(t *testing.T) {
				h, file := target.open(t)
				want := catalogprofile.Of(target.provider, capability)

				got, err := run(t, h, file)
				if !got && err == nil {
					t.Fatal("the probe reported no and gave no reason")
				}
				if got != want.Available {
					t.Errorf("the table says %s %s=%v (%s, checked %q) and the catalog says %v: %v",
						target.provider, capability, want.Available, want.Basis, want.Checked, got, err)
				}
			})
		}
	}

	// What was not checked is the interesting half. Named rather than
	// silently skipped: a capability table whose only verified row is the
	// local filesystem should say so out loud.
	var unverified []string
	for _, p := range catalogprofile.Providers() {
		if !checked[p] {
			unverified = append(unverified, p)
		}
	}
	if len(unverified) > 0 {
		t.Logf("declared but not verified on this run: %s", strings.Join(unverified, ", "))
		t.Logf("set ARTIO_CONFORMANCE_PROVIDER, _URI, _TABLE, _PROPS and _FILE to check one of them")
	}
}

// Whatever else changes, the table has to stay answerable: a claim found by
// experiment carries the day it was found, and a restriction is described in
// one place so an error message and a document cannot disagree about it.
func TestEveryClaimSaysHowItIsKnown(t *testing.T) {
	for _, c := range catalogprofile.Capabilities() {
		for _, p := range append(catalogprofile.Providers(), "hadoop", "") {
			s := catalogprofile.Of(p, c)
			if s.Why == "" {
				t.Errorf("%s/%s: no reason given", p, c)
			}
			if s.Basis == catalogprofile.ByExperiment && s.Checked == "" {
				t.Errorf("%s/%s: found by experiment and carries no date", p, c)
			}
			if s.Basis != catalogprofile.ByExperiment && s.Checked != "" {
				t.Errorf("%s/%s: carries a date %q but was not found by experiment",
					p, c, s.Checked)
			}
		}
	}
}

// A restriction is listed once. The split-commit path and anything that
// explains it to an operator read the same list, so they cannot drift.
func TestRestrictionsAreListedInOnePlace(t *testing.T) {
	got := catalogprofile.Restricted(catalogprofile.MultipleSnapshotsPerCommit)
	if len(got) != 1 || got[0] != "unity" {
		t.Errorf("restricted providers = %v, want [unity]", got)
	}
	for _, p := range got {
		if !oneSnapshotPerCommit(p) {
			t.Errorf("%s is listed as restricted and the commit path does not split for it", p)
		}
	}
	for _, p := range catalogprofile.Providers() {
		if catalogprofile.Of(p, catalogprofile.MultipleSnapshotsPerCommit).Available && oneSnapshotPerCommit(p) {
			t.Errorf("%s is not listed as restricted and the commit path splits for it anyway", p)
		}
	}
}

// What a consumer can ask its own catalog.
//
// Three catalogs are written by three separate artio-load processes, one
// after another, so they diverge for as long as the fan-out takes and
// indefinitely if one of them fails. That is the platform's actual
// consistency model — eventual convergence, per catalog — and until now a
// reader had no way to see where in it their catalog sat. The only thing on a
// snapshot was the batch key, which answers "has this been applied" for the
// loader and nothing at all for a consumer. The business date lived in the run
// manifest, a file on the machine that ran the load, unreachable from another
// cloud.
//
// So each commit now carries the day it was for, and a snapshot load — which
// replaces a day's partition entire — also carries that the day is whole. A
// consumer reads its own table's history and learns how far this catalog has
// been brought, without reaching another cloud and without trusting anything
// outside the catalog it is already reading.
func TestAConsumerCanReadHowFarThisCatalogHasGot(t *testing.T) {
	ctx := context.Background()
	h, file := localHadoopTarget(t)

	// Day one, as a snapshot load lands it: the partition replaced entire.
	filter, err := h.PartitionEqual("day", "d2")
	if err != nil {
		filter = iceberg.AlwaysTrue{}
	}
	if _, err := h.MergeDelete(ctx, filter, []string{file}, map[string]string{
		BusinessDateProp: "2026-09-08",
		DayCompleteProp:  "true",
	}); err != nil {
		t.Fatal(err)
	}
	if err := h.Reload(ctx); err != nil {
		t.Fatal(err)
	}

	date, complete := LatestBusinessDate(h.Tbl)
	if date != "2026-09-08" {
		t.Errorf("the catalog reports %q as its latest business date, want 2026-09-08", date)
	}
	if !complete {
		t.Error("a snapshot load replaced the day's partition and the day is not reported complete")
	}

	// A later commit that names no day must not hide the answer. Compactions,
	// property changes and orphan cleanups all write snapshots, and a reader
	// that looked only at the newest would be told the catalog had got
	// nowhere the moment one of them ran.
	// A second commit that names no day — a real snapshot, since a property
	// change writes metadata without one and would leave the walk untested.
	// This is the shape a compaction or an out-of-band append arrives in.
	other := dayTwoFile(t, warehouseOf(h), [][2]string{{"c", "d3"}, {"d", "d3"}, {"e", "d3"}})
	if err := h.AppendFiles(ctx, []string{other}, map[string]string{
		"artio-load.conformance": "a commit that names no day",
	}); err != nil {
		t.Fatal(err)
	}
	if err := h.Reload(ctx); err != nil {
		t.Fatal(err)
	}
	date, complete = LatestBusinessDate(h.Tbl)
	if date != "2026-09-08" || !complete {
		t.Errorf("after a commit naming no day the catalog reports %q/%v; the walk stopped at the "+
			"newest snapshot instead of the newest one that answers", date, complete)
	}
}

// An append carries the day and does not claim it is finished, because the
// loader cannot know whether more batches for it are coming. The weaker
// statement is the true one, and a consumer that treats "rows have landed"
// as "the day is done" would be reading a claim nobody made.
func TestAnAppendSaysTheDayWithoutClaimingItIsWhole(t *testing.T) {
	ctx := context.Background()
	h, file := localHadoopTarget(t)

	if err := h.AppendFiles(ctx, []string{file}, map[string]string{
		BusinessDateProp: "2026-09-08",
	}); err != nil {
		t.Fatal(err)
	}
	if err := h.Reload(ctx); err != nil {
		t.Fatal(err)
	}
	date, complete := LatestBusinessDate(h.Tbl)
	if date != "2026-09-08" {
		t.Errorf("business date = %q, want 2026-09-08", date)
	}
	if complete {
		t.Error("an append claimed its day was complete")
	}
}

// The watermark, read back from the table that received the batch.
//
// It used to live in a symlink in the state directory of whichever machine ran
// the last load — the fact that decides what the next extract reads, on one
// machine's local disk. Losing that machine started every contract again from
// nothing, and running one contract from two machines gave each its own idea
// of where it had got to with no way to notice they disagreed.
//
// The value is opaque here and that is deliberate: a SQL source's watermark is
// a column's maximum and a Kafka source's is a JSON array of per-partition
// offsets, and the loader has no business knowing which it is holding.
func TestTheWatermarkComesBackFromTheTable(t *testing.T) {
	ctx := context.Background()
	h, file := localHadoopTarget(t)

	const offsets = `[{"partition":0,"first":0,"last":512},{"partition":1,"first":0,"last":97}]`
	if err := h.AppendFiles(ctx, []string{file}, map[string]string{
		WatermarkColumnProp: "kafka.offsets",
		WatermarkValueProp:  offsets,
	}); err != nil {
		t.Fatal(err)
	}
	if err := h.Reload(ctx); err != nil {
		t.Fatal(err)
	}

	column, value := LatestWatermark(h.Tbl)
	if column != "kafka.offsets" {
		t.Errorf("watermark column = %q, want kafka.offsets", column)
	}
	if value != offsets {
		t.Errorf("watermark value = %q, want it back exactly — it is opaque and must not be reshaped", value)
	}

	// A later commit naming no watermark must not look like a contract that
	// has never run. Reading that as "no watermark" would send the next
	// extract back to the beginning of the source.
	other := dayTwoFile(t, warehouseOf(h), [][2]string{{"z", "d9"}})
	if err := h.AppendFiles(ctx, []string{other}, map[string]string{
		"artio-load.conformance": "a commit that names no watermark",
	}); err != nil {
		t.Fatal(err)
	}
	if err := h.Reload(ctx); err != nil {
		t.Fatal(err)
	}
	if column, value = LatestWatermark(h.Tbl); column != "kafka.offsets" || value != offsets {
		t.Errorf("after a commit naming no watermark the table reports %q/%q; the next extract "+
			"would read the source from the beginning", column, value)
	}
}

// Both decisions Open makes about a catalog come from the shared table, and
// both are named so they can be asked without opening one.
//
// The one about multiple snapshots had a test; the one about name mappings was
// an expression inside Open, so nothing exercised it for the only provider it
// concerns — the conformance run reaches a local Hadoop catalog, whose answer
// is the permissive default either way. Breaking Unity's entry in the shared
// table left this package green and the ETL engine red, which is a poor way to
// find out the two are reading the same row.
func TestBothCatalogDecisionsFollowTheSharedTable(t *testing.T) {
	for _, c := range []struct {
		provider          string
		splitCommit, hide bool
	}{
		{"unity", true, true},
		{"glue", false, false},
		{"polaris", false, false},
		{"biglake", false, false},
		{"hive", false, false},
		{"rest", false, false},
		{"", false, false},
	} {
		if got := oneSnapshotPerCommit(c.provider); got != c.splitCommit {
			t.Errorf("%q: splits its commits = %v, want %v", c.provider, got, c.splitCommit)
		}
		if got := omitsNameMapping(c.provider); got != c.hide {
			t.Errorf("%q: leaves the name mapping out = %v, want %v", c.provider, got, c.hide)
		}
	}
}

// What a consumer sees while a split merge is half done.
//
// A catalog that takes only one snapshot per update does the removal and the
// addition as two commits, and between them the day's rows are gone. The
// replay guard already handles that window — the input-manifest key goes on
// the addition alone, so a process that died after the removal leaves nothing
// for the guard to match and the rerun puts the rows back.
//
// The facts a consumer reads have to keep the same window. They did not: every
// property was copied onto the removal, so the first commit of a split
// announced that the day was complete at the moment the partition was emptied.
// A reader between the two commits would have been told to go ahead.
//
// Left off, the reader falls through to the last day that did finish: it
// under-reports for the width of the window and never over-reports, which is
// the direction that can be acted on.
func TestASplitMergeDoesNotAnnounceADayItHasJustEmptied(t *testing.T) {
	props := map[string]string{
		InputManifestProp: "sha256:in",
		BatchKeyProp:      "sha256:batch",
		BusinessDateProp:  "2026-09-08",
		DayCompleteProp:   "true",
	}
	plan := mergePlan(true, true, props)
	if len(plan) != 2 {
		t.Fatalf("split plan has %d commits, want the removal and the addition", len(plan))
	}
	removal, addition := plan[0], plan[1]

	for _, k := range []string{BusinessDateProp, DayCompleteProp, InputManifestProp} {
		if v, ok := removal.props[k]; ok {
			t.Errorf("the removal carries %s=%q; between the two commits the day's rows are gone",
				k, v)
		}
	}
	if removal.props[SupersededProp] != "sha256:in" {
		t.Errorf("the removal lost the superseded marker: %+v", removal.props)
	}

	// And the addition still says everything, because after it the claims are
	// true.
	for k, want := range props {
		if got := addition.props[k]; got != want {
			t.Errorf("the addition's %s = %q, want %q", k, got, want)
		}
	}
}

// The atomic path is one commit, so there is no window and nothing to withhold.
func TestAnAtomicMergeSaysEverythingAtOnce(t *testing.T) {
	props := map[string]string{
		InputManifestProp: "sha256:in",
		BusinessDateProp:  "2026-09-08",
		DayCompleteProp:   "true",
	}
	plan := mergePlan(false, true, props)
	if len(plan) != 1 {
		t.Fatalf("atomic plan has %d commits, want one", len(plan))
	}
	for k, want := range props {
		if got := plan[0].props[k]; got != want {
			t.Errorf("%s = %q, want %q", k, got, want)
		}
	}
}
