package tokstage

import (
	"fmt"
	"testing"
)

// The property the fan-out rests on: how the work was divided must not be
// visible in what was written.
//
// This is the failure that would be worst to ship. A wrong split does not crash
// and does not look wrong — it produces a file full of plausible tokens that
// simply are not the ones the same contract produced yesterday, which breaks
// every join against everything already loaded and is only discovered
// downstream, long after the cleartext is gone.
func TestWorkerCountDoesNotChangeOutput(t *testing.T) {
	const n = 5000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("%03d-%02d-%04d", i%1000, i%100, i%10000)
		present[i] = true
	}

	var want []string
	for _, workers := range []int{1, 2, 3, 4, 8, 16} {
		s, err := New(Options{
			Dataset: "patients", Key: key, Workers: workers,
			Columns: []Column{{Name: "ssn", Class: "pii", Mode: ModeFPE}},
		})
		if err != nil {
			t.Fatalf("workers=%d: %v", workers, err)
		}
		got, err := s.ApplyColumn("ssn", values, present)
		if err != nil {
			t.Fatalf("workers=%d: %v", workers, err)
		}
		if want == nil {
			want = got
			continue
		}
		for i := range got {
			if got[i] != want[i] {
				t.Fatalf("workers=%d: row %d is %q, but one worker produced %q",
					workers, i, got[i], want[i])
			}
		}
	}

	// And it really did encipher: an unchanged column would satisfy the test
	// above perfectly.
	if want[0] == values[0] {
		t.Fatal("values passed through unprotected")
	}
}

// Nulls, empties and protected values interleaved, because the fan-out splits
// the compacted list of values to protect while writing back to positions in
// the original — so an off-by-one in that mapping lands a token in the wrong
// row rather than failing.
func TestFanOutKeepsRowAlignment(t *testing.T) {
	const n = 4000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		switch i % 4 {
		case 0: // null
		case 1:
			present[i] = true // empty but present
		default:
			values[i] = fmt.Sprintf("%09d", i)
			present[i] = true
		}
	}

	s, err := New(Options{
		Dataset: "patients", Key: key, Workers: 4,
		Columns: []Column{{Name: "ssn", Class: "pii", Mode: ModeFPE}},
	})
	if err != nil {
		t.Fatal(err)
	}
	got, err := s.ApplyColumn("ssn", values, present)
	if err != nil {
		t.Fatal(err)
	}

	single, err := New(Options{
		Dataset: "patients", Key: key, Workers: 1,
		Columns: []Column{{Name: "ssn", Class: "pii", Mode: ModeFPE}},
	})
	if err != nil {
		t.Fatal(err)
	}
	want, err := single.ApplyColumn("ssn", values, present)
	if err != nil {
		t.Fatal(err)
	}

	for i := range got {
		if got[i] != want[i] {
			t.Fatalf("row %d: %q with four workers, %q with one", i, got[i], want[i])
		}
	}
	for i := range got {
		if i%4 <= 1 && got[i] != "" {
			t.Fatalf("row %d was null or empty and came back %q", i, got[i])
		}
	}
	if s.Stats().ValuesTokens != single.Stats().ValuesTokens {
		t.Errorf("tokenized count differs: %d vs %d",
			s.Stats().ValuesTokens, single.Stats().ValuesTokens)
	}
	if s.Stats().ValuesEmpty != single.Stats().ValuesEmpty {
		t.Errorf("empty count differs: %d vs %d",
			s.Stats().ValuesEmpty, single.Stats().ValuesEmpty)
	}
}

// A value the cipher refuses — too few encryptable characters for FF1's minimum
// domain — must fail the batch whichever worker happens to hold it, rather than
// leaving that row in the clear among protected neighbours.
func TestFanOutFailsClosedOnABadValue(t *testing.T) {
	const n = 4000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("%09d", i)
		present[i] = true
	}

	for _, at := range []int{0, n / 2, n - 1} {
		bad := append([]string(nil), values...)
		bad[at] = "12" // two digits: a domain of 100
		s, err := New(Options{
			Dataset: "patients", Key: key, Workers: 4,
			Columns: []Column{{Name: "ssn", Class: "pii", Mode: ModeFPE}},
		})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := s.ApplyColumn("ssn", bad, present); err == nil {
			t.Fatalf("a value at row %d that cannot be enciphered was accepted", at)
		}
	}
}
