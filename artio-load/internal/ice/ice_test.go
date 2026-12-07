package ice

import (
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// fakeTable is a minimal snapshotSource: snapshots keyed by ID, one head.
type fakeTable struct {
	snaps map[int64]*table.Snapshot
	head  *table.Snapshot
}

func (f *fakeTable) CurrentSnapshot() *table.Snapshot { return f.head }

func (f *fakeTable) SnapshotByID(id int64) *table.Snapshot { return f.snaps[id] }

func snapWithSHA(id int64, parent *int64, sha string) *table.Snapshot {
	s := &table.Snapshot{SnapshotID: id, ParentSnapshotID: parent}
	if sha != "" {
		s.Summary = &table.Summary{
			Operation:  table.OpAppend,
			Properties: iceberg.Properties{InputManifestProp: sha},
		}
	}
	return s
}

func TestBatchApplied_FoundInAncestry(t *testing.T) {
	// head <- mid <- oldest; the retried batch is the OLDEST commit, so a
	// check of only the current snapshot would miss it.
	parent := int64(2)
	midParent := int64(1)
	ft := &fakeTable{
		snaps: map[int64]*table.Snapshot{
			1: snapWithSHA(1, nil, "sha-old"),
			2: snapWithSHA(2, &midParent, ""),
			3: snapWithSHA(3, &parent, ""),
		},
		head: snapWithSHA(3, &parent, ""),
	}
	// head's own summary is empty; its parent chain carries the SHA on 1.
	ft.snaps[3] = ft.head
	if !batchApplied(ft, "sha-old") {
		t.Error("batch committed three snapshots ago not found in ancestry")
	}
}

func TestBatchApplied_NotPresent(t *testing.T) {
	var parent int64 = 1
	ft := &fakeTable{
		snaps: map[int64]*table.Snapshot{
			1: snapWithSHA(1, nil, "sha-a"),
			2: snapWithSHA(2, &parent, "sha-b"),
		},
	}
	ft.head = ft.snaps[2]
	if batchApplied(ft, "sha-other") {
		t.Error("unrelated batch reported as already applied")
	}
}

func TestBatchApplied_EmptySHA(t *testing.T) {
	ft := &fakeTable{}
	if batchApplied(ft, "") {
		t.Error("empty SHA must never match")
	}
}

func TestBatchApplied_NoSnapshots(t *testing.T) {
	ft := &fakeTable{snaps: map[int64]*table.Snapshot{}}
	if batchApplied(ft, "sha-x") {
		t.Error("empty table reported a matching batch")
	}
}

// ── one snapshot per commit ───────────────────────────────────────────

func TestOneSnapshotPerCommitIsUnityOnly(t *testing.T) {
	// Unity is the catalog that refuses a delete snapshot and an append
	// snapshot in one update; every other destination has always taken both,
	// and must go on taking both.
	for _, provider := range []string{"unity", "UNITY", " unity "} {
		if !oneSnapshotPerCommit(provider) {
			t.Errorf("%q: expected the split-commit path", provider)
		}
	}
	for _, provider := range []string{"", "rest", "polaris", "glue", "biglake", "sql", "hive"} {
		if oneSnapshotPerCommit(provider) {
			t.Errorf("%q: would be split into two commits; only Unity refuses one", provider)
		}
	}
}

func TestMergePlanIsOneCommitByDefault(t *testing.T) {
	// The property every catalog but Unity keeps: removal and addition reach
	// the table together, in one snapshot, carrying the replay guard's key.
	props := map[string]string{InputManifestProp: "sha-1"}
	plan := mergePlan(false, true, props)
	if len(plan) != 1 {
		t.Fatalf("plan has %d commits, want 1: %+v", len(plan), plan)
	}
	if !plan[0].remove || !plan[0].add {
		t.Errorf("the single commit does not do both halves: %+v", plan[0])
	}
	if plan[0].props[InputManifestProp] != "sha-1" {
		t.Errorf("the commit does not carry the input manifest: %v", plan[0].props)
	}
}

func TestMergePlanWithNothingToAddIsStillOneCommit(t *testing.T) {
	// An empty batch still supersedes the partition; there is simply no
	// second half to it.
	for _, split := range []bool{false, true} {
		plan := mergePlan(split, false, map[string]string{InputManifestProp: "sha-1"})
		if len(plan) != 1 {
			t.Fatalf("split=%v: plan has %d commits, want 1", split, len(plan))
		}
		if plan[0].add {
			t.Errorf("split=%v: a commit adds files when there are none", split)
		}
	}
}

func TestSplitMergePlanRemovesBeforeItAdds(t *testing.T) {
	// The order is the correctness argument: a reader caught between the two
	// commits sees the partition missing, not doubled.
	plan := mergePlan(true, true, map[string]string{InputManifestProp: "sha-1"})
	if len(plan) != 2 {
		t.Fatalf("plan has %d commits, want 2: %+v", len(plan), plan)
	}
	if !plan[0].remove || plan[0].add {
		t.Errorf("the first commit is not a removal on its own: %+v", plan[0])
	}
	if plan[1].remove || !plan[1].add {
		t.Errorf("the second commit is not an addition on its own: %+v", plan[1])
	}
}

func TestSplitMergePlanLeavesTheReplayGuardOnTheAddition(t *testing.T) {
	// If the removal carried InputManifestProp, a run that died between the
	// two commits would leave the partition empty AND the rerun refused. The
	// SHA goes on the last commit, so the guard means "fully applied".
	plan := mergePlan(true, true, map[string]string{InputManifestProp: "sha-1", "other": "kept"})
	removal, addition := plan[0], plan[1]

	if got, ok := removal.props[InputManifestProp]; ok {
		t.Errorf("the removal answers the replay guard with %q; a half-done run could not be rerun", got)
	}
	if got := removal.props[SupersededProp]; got != "sha-1" {
		t.Errorf("the removal does not say which input it was made for: %v", removal.props)
	}
	if got := removal.props["other"]; got != "kept" {
		t.Errorf("the removal dropped an unrelated summary property: %v", removal.props)
	}
	if got := addition.props[InputManifestProp]; got != "sha-1" {
		t.Errorf("the addition does not carry the input manifest: %v", addition.props)
	}
	if _, ok := addition.props[SupersededProp]; ok {
		t.Errorf("the addition carries the removal's marker: %v", addition.props)
	}
}

func TestSplitMergeStillTripsTheReplayGuard(t *testing.T) {
	// End to end over the guard itself: after a completed split the table's
	// history is a removal then an addition, and offering the same input
	// manifest again must be refused.
	plan := mergePlan(true, true, map[string]string{InputManifestProp: "sha-1"})
	removalID, additionID := int64(1), int64(2)
	snapshots := map[int64]*table.Snapshot{
		removalID: {SnapshotID: removalID, Summary: &table.Summary{
			Operation: table.OpOverwrite, Properties: iceberg.Properties(plan[0].props)}},
		additionID: {SnapshotID: additionID, ParentSnapshotID: &removalID,
			Summary: &table.Summary{
				Operation: table.OpAppend, Properties: iceberg.Properties(plan[1].props)}},
	}
	full := &fakeTable{snaps: snapshots, head: snapshots[additionID]}
	if !batchApplied(full, "sha-1") {
		t.Error("a completed split load was not recognised as already applied")
	}

	// And the half-done case: the removal committed, the process died. The
	// rerun is the way out, so the guard must NOT claim this batch is done.
	halfway := &fakeTable{snaps: snapshots, head: snapshots[removalID]}
	if batchApplied(halfway, "sha-1") {
		t.Error("a load that died after its removal was refused a rerun, leaving the partition empty")
	}
}
