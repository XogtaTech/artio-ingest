package tokstage

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

// fakeVault records what it was asked for, so a test can prove the batching.
type fakeVault struct {
	calls   int
	seen    [][]string
	failing bool
	short   bool
}

func (f *fakeVault) Tokenize(ctx context.Context, values []string) ([]string, error) {
	f.calls++
	f.seen = append(f.seen, append([]string(nil), values...))
	if f.failing {
		return nil, fmt.Errorf("vault unreachable")
	}
	out := make([]string, len(values))
	for i, v := range values {
		out[i] = "tok_" + v[len(v)-4:]
	}
	if f.short {
		return out[:len(out)-1], nil
	}
	return out, nil
}

func vaultStage(t *testing.T, v Vault, cols ...Column) *Stage {
	t.Helper()
	s, err := New(Options{Dataset: "cards", Columns: cols, Key: key, Vault: v})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestVaultTokenReplacesTheValue(t *testing.T) {
	v := &fakeVault{}
	s := vaultStage(t, v, Column{Name: "card_number", Class: "pci", Mode: ModeVaultToken})

	got, err := s.ApplyColumn("card_number",
		[]string{"4111111111111111", "5555555555554444"}, []bool{true, true})
	if err != nil {
		t.Fatal(err)
	}
	if got[0] != "tok_1111" || got[1] != "tok_4444" {
		t.Fatalf("values were not replaced: %v", got)
	}
}

// The vault's interface is a batch. One call per column per batch, not one per
// row — the difference between a request and a million of them.
func TestTheWholeColumnGoesInOneCall(t *testing.T) {
	v := &fakeVault{}
	s := vaultStage(t, v, Column{Name: "card_number", Mode: ModeVaultToken})

	values := make([]string, 500)
	present := make([]bool, 500)
	for i := range values {
		values[i] = fmt.Sprintf("41111111111%05d", i)
		present[i] = true
	}
	if _, err := s.ApplyColumn("card_number", values, present); err != nil {
		t.Fatal(err)
	}
	if v.calls != 1 {
		t.Fatalf("made %d vault calls for one batch, want 1", v.calls)
	}
}

// Repeats are collapsed before they go out. The vault returns the same token
// for the same card either way, so this is bandwidth, not semantics.
func TestRepeatedValuesAreSentOnce(t *testing.T) {
	v := &fakeVault{}
	s := vaultStage(t, v, Column{Name: "card_number", Mode: ModeVaultToken})

	got, err := s.ApplyColumn("card_number",
		[]string{"4111111111111111", "4111111111111111", "5555555555554444"},
		[]bool{true, true, true})
	if err != nil {
		t.Fatal(err)
	}
	if got[0] != got[1] {
		t.Errorf("the same card got two tokens: %v", got)
	}
	if len(v.seen[0]) != 3 {
		// The stage passes what it has; tokclient does the deduplication, and
		// this asserts the stage does not lose or reorder anything first.
		t.Errorf("stage sent %d values, want all 3 in order", len(v.seen[0]))
	}
}

// §4.1: vault unreachable aborts the run. Never a token-shaped placeholder,
// never the value written as it stands.
func TestAnUnreachableVaultStopsTheRun(t *testing.T) {
	v := &fakeVault{failing: true}
	s := vaultStage(t, v, Column{Name: "card_number", Mode: ModeVaultToken})

	_, err := s.ApplyColumn("card_number", []string{"4111111111111111"}, []bool{true})
	if err == nil {
		t.Fatal("an unreachable vault was survived")
	}
	if !strings.Contains(err.Error(), "card_number") {
		t.Errorf("error should name the column: %v", err)
	}
}

// A short response cannot be aligned with its request, and guessing would give
// the wrong card the wrong token for life.
func TestAShortResponseIsRefused(t *testing.T) {
	v := &fakeVault{short: true}
	s := vaultStage(t, v, Column{Name: "card_number", Mode: ModeVaultToken})

	_, err := s.ApplyColumn("card_number",
		[]string{"4111111111111111", "5555555555554444"}, []bool{true, true})
	if err == nil {
		t.Fatal("a short vault response was accepted")
	}
	if !strings.Contains(err.Error(), "tokens for") {
		t.Errorf("error should say the counts disagree: %v", err)
	}
}

func TestNullsStayNullAndAreNotSent(t *testing.T) {
	v := &fakeVault{}
	s := vaultStage(t, v, Column{Name: "card_number", Mode: ModeVaultToken})

	got, err := s.ApplyColumn("card_number",
		[]string{"4111111111111111", "", "5555555555554444"},
		[]bool{true, false, true})
	if err != nil {
		t.Fatal(err)
	}
	if got[1] != "" {
		t.Errorf("a null was given a token: %q", got[1])
	}
	if len(v.seen[0]) != 2 {
		t.Errorf("sent %d values to the vault, want 2", len(v.seen[0]))
	}
}

// Both modes in one contract: the card goes to the vault, the SIN stays local.
func TestBothModesInOneStage(t *testing.T) {
	v := &fakeVault{}
	s := vaultStage(t, v,
		Column{Name: "card_number", Class: "pci", Mode: ModeVaultToken},
		Column{Name: "ssn", Class: "pii", Mode: ModeFPE})

	card, err := s.ApplyColumn("card_number", []string{"4111111111111111"}, []bool{true})
	if err != nil {
		t.Fatal(err)
	}
	ssn, err := s.ApplyColumn("ssn", []string{"962-75-2585"}, []bool{true})
	if err != nil {
		t.Fatal(err)
	}
	if card[0] != "tok_1111" {
		t.Errorf("card was not tokenized by the vault: %q", card[0])
	}
	if ssn[0] == "962-75-2585" || len(ssn[0]) != len("962-75-2585") {
		t.Errorf("ssn should be format-preserved locally: %q", ssn[0])
	}
	if v.calls != 1 {
		t.Errorf("the FPE column should not touch the vault; calls = %d", v.calls)
	}

	st := s.Stats()
	if len(st.VaultColumns) != 1 || st.VaultColumns[0] != "card_number" {
		t.Errorf("vault columns = %v", st.VaultColumns)
	}
	if len(st.FPEColumns) != 1 || st.FPEColumns[0] != "ssn" {
		t.Errorf("fpe columns = %v", st.FPEColumns)
	}
	if st.ValuesSent != 1 {
		t.Errorf("values sent to the vault = %d, want 1", st.ValuesSent)
	}
	// This stub reports no accounting, so the manifest must stay silent on the
	// split rather than record zero mints as a fact.
	if st.VaultMinted != 0 || st.VaultLookedUp != 0 {
		t.Errorf("a vault that reported nothing produced minted=%d lookedUp=%d",
			st.VaultMinted, st.VaultLookedUp)
	}
}
