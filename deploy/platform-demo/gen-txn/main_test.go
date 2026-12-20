package main

import "testing"

// cardFor reduces a hash modulo -cards: zero divides by zero and a negative
// count turns into a huge unsigned modulus, so both are refused up front.
func TestCheckCountsRefusesEmptyRanges(t *testing.T) {
	for _, tc := range []struct{ customers, cards int64 }{{1, 0}, {1, -5}, {0, 10}, {-1, 10}} {
		if checkCounts(tc.customers, tc.cards) == nil {
			t.Errorf("customers %d, cards %d: accepted", tc.customers, tc.cards)
		}
	}
	if err := checkCounts(10, 2); err != nil {
		t.Errorf("a real range was refused: %v", err)
	}
}
