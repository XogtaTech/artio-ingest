package tokstage

import (
	"context"
	"testing"
)

// Names drives whether the caller builds a tokenize stage at all. A mode
// missing from it is not a partial failure: the stage is dropped and the
// column is written in the clear, silently, with a manifest that says nothing
// was wrong. Every mode belongs here, including any added later.
func TestNamesCoversEveryMode(t *testing.T) {
	cols := []Column{
		{Name: "a", Class: "pii", Mode: ModeFPE, TweakScope: "column"},
		{Name: "b", Class: "pii", Mode: ModePseudonymize, TweakScope: "dataset"},
		{Name: "c", Class: "pii", Mode: ModeMask, MaskKeepLast: 2},
		{Name: "d", Class: "pci", Mode: ModeVaultToken},
	}
	s, err := New(Options{
		Dataset: "d", Columns: cols,
		Key:   make([]byte, 16),
		Vault: stubVault{},
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	got := s.Names()
	if len(got) != len(cols) {
		t.Fatalf("Names() returned %d of %d protected columns: %v", len(got), len(cols), got)
	}
	seen := map[string]bool{}
	for _, n := range got {
		seen[n] = true
	}
	for _, c := range cols {
		if !seen[c.Name] {
			t.Errorf("column %q (mode %s) is missing from Names(); it would be written in the clear",
				c.Name, c.Mode)
		}
	}
}

type stubVault struct{}

func (stubVault) Tokenize(_ context.Context, values []string) ([]string, error) {
	out := make([]string, len(values))
	for i := range values {
		out[i] = "tok"
	}
	return out, nil
}
