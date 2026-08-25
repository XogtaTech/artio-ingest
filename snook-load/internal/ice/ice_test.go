package ice

import (
	"testing"

	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/table"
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
