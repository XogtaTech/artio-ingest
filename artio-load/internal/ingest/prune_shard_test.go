package ingest

import (
	"encoding/binary"
	"fmt"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
)

// How much of a table a copy-on-write upsert has to rewrite.
//
// Pruning decides that, and it decides it from where the batch's keys actually
// are rather than from the span between its lowest and highest. The difference
// is the whole cost of a merge on a key space with holes in it, which is most
// of them.

func intBound(v int64) []byte {
	b := make([]byte, 8)
	binary.LittleEndian.PutUint64(b, uint64(v))
	return b
}

// shardedTable is ten files, each holding a contiguous thousand keys — the
// layout the loader asks for when it says to partition or sort by the merge key.
func shardedTable() []ice.DataFileInfo {
	files := make([]ice.DataFileInfo, 0, 10)
	for i := int64(0); i < 10; i++ {
		lo, hi := i*1000, i*1000+999
		files = append(files, ice.DataFileInfo{
			Path:        fmt.Sprintf("shard-%d.parquet", i),
			RecordCount: 1000,
			Lower:       map[string][]byte{"id": intBound(lo)},
			Upper:       map[string][]byte{"id": intBound(hi)},
		})
	}
	return files
}

// batch builds a key set the way BuildKeySet does — the keys themselves, not
// just their extremes.
func batch(ids ...int64) *KeySet {
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"id"}}
	ks.colValues = []map[string]struct{}{{}}
	for _, id := range ids {
		v := fmt.Sprint(id)
		ks.Keys[v] = struct{}{}
		ks.colValues[0][v] = struct{}{}
		ks.trackRange(v)
	}
	return ks
}

func TestBatchInsideOneShardRewritesOneShard(t *testing.T) {
	affected, pruned := Prune(shardedTable(), batch(3001, 3500, 3999))
	if len(affected) != 1 || pruned != 9 {
		t.Fatalf("affected=%d pruned=%d, want 1 and 9", len(affected), pruned)
	}
}

func TestDistantKeysNoLongerRewriteEverythingBetween(t *testing.T) {
	// Two rows at opposite ends of the key space. The span between them covers
	// the table; the keys themselves touch two shards. This rewrote all ten
	// before pruning looked at the keys rather than the span.
	affected, pruned := Prune(shardedTable(), batch(1, 9999))
	if pruned != 8 || len(affected) != 2 {
		t.Fatalf("affected=%d pruned=%d, want 2 and 8", len(affected), pruned)
	}
	t.Logf("2 rows now rewrite %d shards instead of 10 — %d rows instead of 10,000",
		len(affected), len(affected)*1000)
}

func TestScatteredKeysTouchOnlyTheirShards(t *testing.T) {
	// One key in each of three shards, spread across the space.
	affected, pruned := Prune(shardedTable(), batch(500, 4500, 8500))
	if len(affected) != 3 || pruned != 7 {
		t.Fatalf("affected=%d pruned=%d, want 3 and 7", len(affected), pruned)
	}
}

func TestEveryShardTouchedIsStillEveryShard(t *testing.T) {
	// The honest case: a batch that really does reach all ten prunes none, and
	// should not pretend otherwise.
	affected, pruned := Prune(shardedTable(),
		batch(500, 1500, 2500, 3500, 4500, 5500, 6500, 7500, 8500, 9500))
	if len(affected) != 10 || pruned != 0 {
		t.Fatalf("affected=%d pruned=%d, want 10 and 0", len(affected), pruned)
	}
}

func TestCompositeKeyPrunesOnEveryColumn(t *testing.T) {
	// (tenant, id) with one tenant across the table. Tenant excludes nothing;
	// id excludes nine files in ten, and used never to be consulted.
	var files []ice.DataFileInfo
	for i := int64(0); i < 10; i++ {
		files = append(files, ice.DataFileInfo{
			Path:        fmt.Sprintf("shard-%d.parquet", i),
			RecordCount: 1000,
			Lower: map[string][]byte{
				"tenant": intBound(1), "id": intBound(i * 1000)},
			Upper: map[string][]byte{
				"tenant": intBound(1), "id": intBound(i*1000 + 999)},
		})
	}
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"tenant", "id"}}
	ks.colValues = []map[string]struct{}{{"1": {}}, {"3500": {}}}

	affected, pruned := Prune(files, ks)
	if len(affected) != 1 || pruned != 9 {
		t.Fatalf("affected=%d pruned=%d, want 1 and 9 — the id column decides this",
			len(affected), pruned)
	}
}

func TestAFileWithoutStatsIsAlwaysRewritten(t *testing.T) {
	// No bounds means no basis to exclude it, and excluding it would drop rows
	// that should have been superseded.
	files := append(shardedTable(), ice.DataFileInfo{
		Path: "no-stats.parquet", RecordCount: 500,
	})
	affected, _ := Prune(files, batch(3001, 3500))
	for _, f := range affected {
		if f.Path == "no-stats.parquet" {
			return
		}
	}
	t.Fatal("a file with no bounds was pruned, which can drop live rows")
}

func TestStringKeysPruneToo(t *testing.T) {
	files := []ice.DataFileInfo{
		{Path: "a.parquet", Lower: map[string][]byte{"k": []byte("aaa")},
			Upper: map[string][]byte{"k": []byte("azz")}},
		{Path: "m.parquet", Lower: map[string][]byte{"k": []byte("maa")},
			Upper: map[string][]byte{"k": []byte("mzz")}},
		{Path: "z.parquet", Lower: map[string][]byte{"k": []byte("zaa")},
			Upper: map[string][]byte{"k": []byte("zzz")}},
	}
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"k"}}
	ks.colValues = []map[string]struct{}{{"aab": {}, "zab": {}}}

	// The span aab..zab covers all three; the two keys touch the outer two.
	affected, pruned := Prune(files, ks)
	if len(affected) != 2 || pruned != 1 {
		t.Fatalf("affected=%d pruned=%d, want 2 and 1", len(affected), pruned)
	}
}

func TestAHandBuiltKeySetStillPrunesOnItsSpan(t *testing.T) {
	// Callers that only set the min/max pair keep the behaviour they had. The
	// change raises a floor rather than requiring anything new of them.
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: []string{"id"}}
	ks.trackRange("3001")
	ks.trackRange("3999")
	affected, pruned := Prune(shardedTable(), ks)
	if len(affected) != 1 || pruned != 9 {
		t.Fatalf("affected=%d pruned=%d, want 1 and 9 from the span alone",
			len(affected), pruned)
	}
}

func TestIntervalsAreCappedWithoutLosingRows(t *testing.T) {
	// A batch with more runs than the cap merges neighbours. Merging widens an
	// interval, which can only keep a file that might have been pruned — never
	// prune one that should have been kept.
	ids := make([]int64, 0, maxIntervals*2)
	for i := int64(0); i < int64(maxIntervals)*2; i++ {
		ids = append(ids, i*10) // every tenth value, so no two runs join
	}
	ks := batch(ids...)
	if got := len(ks.Ranges()[0].intervals); got > maxIntervals {
		t.Fatalf("%d intervals, cap is %d", got, maxIntervals)
	}
	// Every key must still fall inside some interval.
	for _, id := range ids {
		if !ks.Ranges()[0].overlaps(id, id, "", "") {
			t.Fatalf("key %d fell outside every interval after capping", id)
		}
	}
}
