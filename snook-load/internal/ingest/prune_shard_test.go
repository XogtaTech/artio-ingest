package ingest

import (
	"encoding/binary"
	"testing"

	"github.com/XogtaTech/snook-load/internal/ice"
)

// How much of a table a copy-on-write upsert has to rewrite.
//
// Pruning decides that, and it currently asks one question: does this file's
// key range overlap the batch's single [min, max]? That is the same shape of
// reasoning the extract splitter used to make about key spaces, and it fails
// the same way — one distant key stretches the range over everything, and a
// batch of two rows rewrites the whole table.

func intBound(v int64) []byte {
	b := make([]byte, 8)
	binary.LittleEndian.PutUint64(b, uint64(v))
	return b
}

// shardedTable is ten files, each holding a contiguous thousand keys — the
// layout the loader's own warning asks for when it says to partition or sort
// the table by the merge key.
func shardedTable() []ice.DataFileInfo {
	files := make([]ice.DataFileInfo, 0, 10)
	for i := int64(0); i < 10; i++ {
		lo, hi := i*1000, i*1000+999
		files = append(files, ice.DataFileInfo{
			Path:        "shard-" + string(rune('a'+i)) + ".parquet",
			RecordCount: 1000,
			Lower:       map[string][]byte{"id": intBound(lo)},
			Upper:       map[string][]byte{"id": intBound(hi)},
		})
	}
	return files
}

func keysIn(ids ...int64) *KeySet {
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"id"}, IsInt: true}
	for i, id := range ids {
		if i == 0 || id < ks.MinInt {
			ks.MinInt = id
		}
		if i == 0 || id > ks.MaxInt {
			ks.MaxInt = id
		}
	}
	return ks
}

func TestPruningIsShardLevelWhenTheBatchIsLocal(t *testing.T) {
	// A batch confined to one shard rewrites one shard. This is the case that
	// works, and it is why partitioning or sorting by the merge key is the
	// standing advice.
	affected, pruned := Prune(shardedTable(), keysIn(3001, 3500, 3999))
	if len(affected) != 1 {
		t.Fatalf("rewriting %d files for a batch inside one shard", len(affected))
	}
	if pruned != 9 {
		t.Fatalf("pruned %d of 10, want 9", pruned)
	}
}

func TestOneDistantKeyDefeatsPruningEntirely(t *testing.T) {
	// Two rows, at opposite ends of the key space. Every shard between them is
	// rewritten although not one of its rows is superseded.
	//
	// This is not a hypothetical shape: a surrogate key after years of deletes,
	// a late correction to an old record, a backfill arriving beside today's
	// rows. The extract side hit exactly this and answered it by bucketing the
	// key space instead of reasoning over its extremes.
	affected, pruned := Prune(shardedTable(), keysIn(1, 9999))
	if pruned != 0 || len(affected) != 10 {
		t.Fatalf("pruned %d, affected %d — the range test has improved and this "+
			"test should be rewritten to describe what it does now", pruned, len(affected))
	}
	t.Logf("two rows rewrite all %d shards (%d rows) — the cost of testing "+
		"against one global range rather than the keys themselves",
		len(affected), 10*1000)
}

func TestAFileWithoutStatsIsAlwaysRewritten(t *testing.T) {
	// Correct and worth pinning: no bounds means no basis to exclude it, and
	// excluding it would drop rows that should have been superseded.
	files := append(shardedTable(), ice.DataFileInfo{
		Path: "no-stats.parquet", RecordCount: 500,
	})
	affected, _ := Prune(files, keysIn(3001, 3500))
	found := false
	for _, f := range affected {
		if f.Path == "no-stats.parquet" {
			found = true
		}
	}
	if !found {
		t.Fatal("a file with no bounds was pruned, which can drop live rows")
	}
}

func TestOnlyTheFirstKeyColumnPrunes(t *testing.T) {
	// A composite key (tenant, id) where every file holds the same tenant and a
	// distinct band of ids. The second column would exclude nine files in ten;
	// the first excludes none, and the first is the only one consulted.
	//
	// Nothing says so at author time, so a merge key chosen for its meaning
	// rather than its selectivity turns every upsert into a full rewrite.
	var files []ice.DataFileInfo
	for i := int64(0); i < 10; i++ {
		files = append(files, ice.DataFileInfo{
			Path:        "shard.parquet",
			RecordCount: 1000,
			Lower: map[string][]byte{
				"tenant": intBound(1), "id": intBound(i * 1000)},
			Upper: map[string][]byte{
				"tenant": intBound(1), "id": intBound(i*1000 + 999)},
		})
	}
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"tenant", "id"},
		IsInt: true, MinInt: 1, MaxInt: 1}

	affected, pruned := Prune(files, ks)
	if pruned != 0 || len(affected) != 10 {
		t.Fatalf("pruned %d of 10 — pruning now consults more than the first key "+
			"column and this test should describe what it does instead", pruned)
	}
	t.Log("all 10 shards rewritten: tenant is not selective, and id — which is — " +
		"is never looked at")
}
