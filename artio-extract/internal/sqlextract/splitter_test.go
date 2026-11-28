package sqlextract

import (
	"fmt"
	"strings"
	"testing"
)

// Boundary generation is pure, so the arithmetic that decides whether a
// parallel run is actually parallel can be tested without a database. That is
// the point of keeping it separate: the failure being guarded against is not an
// error, it is six workers where five read nothing.

func dense(n int64) Analysis {
	return Analysis{Column: "id", Numeric: true, Min: 1, Max: n, HasBounds: true,
		DistinctCount: n, HasDistinct: true, TotalRows: n}
}

func sparse() Analysis {
	// A thousand ids scattered over a million: the shape a surrogate key takes
	// after years of deletes, or an id space partitioned by region.
	return Analysis{Column: "id", Numeric: true, Min: 1, Max: 1_000_000,
		HasBounds: true, DistinctCount: 1000, HasDistinct: true, TotalRows: 1000}
}

func TestDenseKeyPicksRange(t *testing.T) {
	if got := ChooseStrategy(dense(10_000), ""); got != StrategyRange {
		t.Fatalf("strategy = %s, want range", got)
	}
}

func TestSparseKeyPrefersNTileWhenPercentilesExist(t *testing.T) {
	// The case equal-width ranges get wrong. Density here is 0.001, so cutting
	// the span evenly puts nearly every row in whichever partition happens to
	// cover the populated region.
	a := sparse()
	if a.IsDense() {
		t.Fatal("a thousand ids over a million was judged dense")
	}
	a.Percentiles = []int64{250, 500, 750}
	if got := ChooseStrategy(a, ""); got != StrategyNTile {
		t.Fatalf("strategy = %s, want ntile", got)
	}
}

func TestSparseKeyFallsBackToRangeWithoutPercentiles(t *testing.T) {
	// A lopsided split beats refusing to run, and beats paying for a sort.
	if got := ChooseStrategy(sparse(), ""); got != StrategyRange {
		t.Fatalf("strategy = %s, want range as the fallback", got)
	}
}

func TestNonNumericKeyPaginates(t *testing.T) {
	// Ordered but not divisible — a composite key, or a date held as text,
	// which is most of what comes off a mainframe.
	a := Analysis{Column: "member_id", Numeric: false, TotalRows: 5000}
	if got := ChooseStrategy(a, ""); got != StrategyPagination {
		t.Fatalf("strategy = %s, want pagination", got)
	}
}

func TestForcedStrategyWins(t *testing.T) {
	if got := ChooseStrategy(dense(100), StrategyPagination); got != StrategyPagination {
		t.Fatalf("an explicit choice was overridden: %s", got)
	}
}

func TestRangeBoundariesCoverEverythingExactlyOnce(t *testing.T) {
	// The property that matters: every id lands in one partition. A gap loses
	// rows silently and an overlap duplicates them, and both pass a row count
	// that only checks the total is non-zero.
	a := dense(1000)
	bounds, err := Boundaries(a, 4, StrategyRange, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	if len(bounds) != 4 {
		t.Fatalf("got %d partitions, want 4", len(bounds))
	}
	covered := map[int64]int{}
	for _, b := range bounds {
		lo, hi := parseRange(t, b.Where)
		for v := lo; v <= hi; v++ {
			covered[v]++
		}
	}
	for v := a.Min; v <= a.Max; v++ {
		switch covered[v] {
		case 1:
		case 0:
			t.Fatalf("id %d is in no partition", v)
		default:
			t.Fatalf("id %d is in %d partitions", v, covered[v])
		}
	}
}

func TestNullsGoToExactlyOnePartition(t *testing.T) {
	// A row with a NULL key is still a row. Dropping it loses data; claiming
	// it twice duplicates it.
	bounds, err := Boundaries(dense(100), 4, StrategyRange, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	claims := 0
	for _, b := range bounds {
		if strings.Contains(b.Where, "IS NULL") {
			claims++
		}
	}
	if claims != 1 {
		t.Fatalf("%d partitions claim the NULLs, want exactly 1", claims)
	}
}

func TestFewerValuesThanWorkersShrinksTheSplit(t *testing.T) {
	// Eight workers over three ids means five that read nothing while holding
	// a connection open against the source.
	bounds, err := Boundaries(dense(3), 8, StrategyRange, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	if len(bounds) > 3 {
		t.Fatalf("got %d partitions for 3 values", len(bounds))
	}
}

func TestNTileBoundariesAreContiguousAndDisjoint(t *testing.T) {
	a := sparse()
	a.Percentiles = []int64{100, 200, 900}
	bounds, err := Boundaries(a, 4, StrategyNTile, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	prevHi := int64(-1)
	for i, b := range bounds {
		lo, hi := parseRange(t, b.Where)
		if i > 0 && lo != prevHi+1 {
			t.Fatalf("partition %d starts at %d, previous ended at %d", i, lo, prevHi)
		}
		if hi < lo {
			t.Fatalf("partition %d is inverted: %d..%d", i, lo, hi)
		}
		prevHi = hi
	}
	if prevHi != a.Max {
		t.Fatalf("last partition ends at %d, want %d", prevHi, a.Max)
	}
}

func TestDuplicatePercentilesDoNotProduceEmptyPartitions(t *testing.T) {
	// A value dense enough to fill a whole bucket makes two cut points equal.
	// Emitting the range between them would be a worker with nothing to read.
	a := sparse()
	a.Percentiles = []int64{500, 500, 500}
	bounds, err := Boundaries(a, 4, StrategyNTile, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	for i, b := range bounds {
		lo, hi := parseRange(t, b.Where)
		if lo > hi {
			t.Fatalf("partition %d is empty: %d..%d", i, lo, hi)
		}
	}
}

func TestPaginationCoversEveryRowOnce(t *testing.T) {
	a := Analysis{Column: "member_id", Numeric: false, TotalRows: 1000}
	bounds, err := Boundaries(a, 3, StrategyPagination, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	var seen int64
	next := int64(0)
	for i, b := range bounds {
		if b.Offset != next {
			t.Fatalf("partition %d starts at %d, previous ended at %d", i, b.Offset, next)
		}
		if b.OrderBy == "" {
			t.Fatalf("partition %d paginates without an order — the split would "+
				"not be stable between workers", i)
		}
		seen += b.Fetch
		next = b.Offset + b.Fetch
	}
	if seen != a.TotalRows {
		t.Fatalf("partitions cover %d rows, table has %d", seen, a.TotalRows)
	}
}

func TestPaginationDialects(t *testing.T) {
	// A wrong guess here is a full scan rather than an error.
	for _, tc := range []struct{ dialect, want string }{
		{"postgres", "LIMIT"},
		{"mysql", "LIMIT"},
		{"oracle", "FETCH NEXT"},
		{"sqlserver", "FETCH NEXT"},
		{"db2", "FETCH NEXT"},
	} {
		got := Paginate("SELECT * FROM t", "id", 100, 50, tc.dialect)
		if !strings.Contains(got, tc.want) {
			t.Errorf("%s: %q missing %q", tc.dialect, got, tc.want)
		}
	}
}

func TestSinglePartitionTakesEverything(t *testing.T) {
	bounds, err := Boundaries(dense(100), 1, StrategyRange, "postgres")
	if err != nil {
		t.Fatalf("boundaries: %v", err)
	}
	if len(bounds) != 1 || !strings.Contains(bounds[0].Where, "IS NULL") {
		t.Fatalf("single partition does not take the NULLs: %+v", bounds)
	}
}

// parseRange pulls the literal bounds back out of a predicate, so a test can
// assert on coverage rather than on the exact string.
func parseRange(t *testing.T, where string) (int64, int64) {
	t.Helper()
	cleaned := strings.NewReplacer("(", "", ")", "").Replace(where)
	if i := strings.Index(cleaned, " OR "); i >= 0 {
		cleaned = cleaned[:i]
	}
	var lo, hi int64
	if _, err := fmt.Sscanf(strings.TrimSpace(cleaned),
		"id >= %d AND id <= %d", &lo, &hi); err != nil {
		t.Fatalf("cannot read bounds from %q: %v", where, err)
	}
	return lo, hi
}
