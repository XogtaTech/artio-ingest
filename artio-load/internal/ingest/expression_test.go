package ingest

import (
	"errors"
	"strconv"
	"strings"
	"testing"
)

// The predicate is what lets Iceberg choose merge-on-read, so it has to mean
// exactly what the key set means. The dangerous failure here is not an error —
// it is a predicate that is well-formed, matches nothing, and reports success.

func TestSingleIntegerKeyBecomesAnIsIn(t *testing.T) {
	ks := keySet([]string{"id"}, "3", "1", "2")
	expr, err := DeleteExpression(ks, map[string]bool{"id": true})
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	s := expr.String()
	if !strings.Contains(strings.ToLower(s), "in") {
		t.Fatalf("expected a set predicate, got %s", s)
	}
	// Typed as integers, not as the strings the key set holds. An int64 column
	// compared against "1" matches nothing and says nothing.
	if strings.Contains(s, `"1"`) || strings.Contains(s, `'1'`) {
		t.Fatalf("integer key was quoted as a string: %s", s)
	}
}

func TestStringKeyStaysAString(t *testing.T) {
	ks := keySet([]string{"member_id"}, "M001", "M002")
	expr, err := DeleteExpression(ks, map[string]bool{})
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	if !strings.Contains(expr.String(), "M001") {
		t.Fatalf("string key missing from predicate: %s", expr.String())
	}
}

func TestIntegerColumnWithAnUnparseableKeyIsAnError(t *testing.T) {
	// Better to refuse than to emit a predicate that cannot match.
	ks := keySet([]string{"id"}, "not-a-number")
	if _, err := DeleteExpression(ks, map[string]bool{"id": true}); err == nil {
		t.Fatal("a non-numeric key on an integer column was accepted")
	}
}

func TestCompositeKeyBecomesADisjunctionOfConjunctions(t *testing.T) {
	ks := keySet([]string{"id", "region"},
		"1"+keySep+"eu", "2"+keySep+"us")
	expr, err := DeleteExpression(ks, map[string]bool{"id": true})
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	s := expr.String()
	for _, want := range []string{"eu", "us"} {
		if !strings.Contains(s, want) {
			t.Errorf("predicate is missing %q: %s", want, s)
		}
	}
}

func TestCompositeKeyWithTheWrongPartCountIsRejected(t *testing.T) {
	ks := &KeySet{KeyCols: []string{"id", "region"}, Keys: map[string]struct{}{"1": {}}}
	if _, err := DeleteExpression(ks, map[string]bool{"id": true}); err == nil {
		t.Fatal("a key with too few parts was accepted")
	}
}

func TestLargeCompositeBatchDeclinesRatherThanBuildingAMonster(t *testing.T) {
	// Two expression nodes per key, all evaluated per candidate row. Past the
	// cap the rewrite is faster, and the caller falls back to it.
	ks := &KeySet{KeyCols: []string{"id", "region"}, Keys: map[string]struct{}{}}
	for i := 0; i <= MaxExpressionKeys; i++ {
		ks.Keys[strconv.Itoa(i)+keySep+"eu"] = struct{}{}
	}
	_, err := DeleteExpression(ks, map[string]bool{"id": true})
	if !errors.Is(err, ErrTooManyKeys) {
		t.Fatalf("expected ErrTooManyKeys, got %v", err)
	}
}

func TestLargeSingleColumnBatchIsStillFine(t *testing.T) {
	// One IsIn backed by a set, so the cap does not apply — and should not,
	// because this is the common shape.
	ks := &KeySet{KeyCols: []string{"id"}, Keys: map[string]struct{}{}}
	for i := 0; i <= MaxExpressionKeys*2; i++ {
		ks.Keys[strconv.Itoa(i)] = struct{}{}
	}
	if _, err := DeleteExpression(ks, map[string]bool{"id": true}); err != nil {
		t.Fatalf("a large single-column batch was refused: %v", err)
	}
}

func TestSingleColumnPredicateIsTheSameSetEveryBuild(t *testing.T) {
	// Not string equality. iceberg-go keeps set literals in a Go map, so
	// IsIn's String() renders in whatever order the map iterates — the
	// predicate is identical, its text is not. Asserting on the text would be
	// testing the library's map, and it fails about half the time.
	ks := keySet([]string{"id"}, "5", "1", "9", "3")
	want := map[string]bool{"5": true, "1": true, "9": true, "3": true}

	for i := 0; i < 20; i++ {
		expr, err := DeleteExpression(ks, map[string]bool{"id": true})
		if err != nil {
			t.Fatalf("build: %v", err)
		}
		s := expr.String()
		for v := range want {
			if !strings.Contains(s, v) {
				t.Fatalf("build %d lost value %s: %s", i, v, s)
			}
		}
	}
}

func TestCompositePredicateIsStableAcrossBuilds(t *testing.T) {
	// The disjunction is built in sorted order and rendered in it, so this one
	// genuinely is byte-stable — and it is the case where instability would be
	// hardest to spot, because the expression is large.
	ks := keySet([]string{"id", "region"},
		"3"+keySep+"eu", "1"+keySep+"us", "2"+keySep+"ap")
	first, err := DeleteExpression(ks, map[string]bool{"id": true})
	if err != nil {
		t.Fatalf("build: %v", err)
	}
	for i := 0; i < 20; i++ {
		again, err := DeleteExpression(ks, map[string]bool{"id": true})
		if err != nil {
			t.Fatalf("build: %v", err)
		}
		if again.String() != first.String() {
			t.Fatalf("composite predicate varies:\n%s\n%s", first, again)
		}
	}
}

func TestEmptyKeySetIsRejected(t *testing.T) {
	// A predicate matching everything would delete the table.
	ks := &KeySet{KeyCols: []string{"id"}, Keys: map[string]struct{}{}}
	if _, err := DeleteExpression(ks, map[string]bool{"id": true}); err == nil {
		t.Fatal("an empty key set produced a predicate")
	}
}
