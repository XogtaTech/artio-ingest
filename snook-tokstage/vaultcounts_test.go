package tokstage

import (
	"context"
	"fmt"
	"testing"
)

// countingVault reports the split the way a real client does.
type countingVault struct {
	calls              int
	minted, lookedUp   int64
	reported           bool
	perCallMintedRatio int // 1 in N values is new
}

func (v *countingVault) Tokenize(_ context.Context, values []string) ([]string, error) {
	v.calls++
	out := make([]string, len(values))
	for i, s := range values {
		out[i] = fmt.Sprintf("tok%08x", len(s)*31+i)
	}
	n := int64(len(values))
	newOnes := n / int64(v.perCallMintedRatio)
	v.minted += newOnes
	v.lookedUp += n - newOnes
	return out, nil
}

func (v *countingVault) VaultCounts() (int64, int64, bool) {
	return v.minted, v.lookedUp, v.reported
}

// The manifest has to distinguish the card the vault had never seen from the
// card it already held. Reporting the total as "minted" made a first load and
// its ninth reload look identical in the evidence.
func TestManifestSeparatesMintFromLookup(t *testing.T) {
	v := &countingVault{reported: true, perCallMintedRatio: 10}
	s, err := New(Options{
		Dataset: "cards", Key: key, Vault: v,
		Columns: []Column{{Name: "card_number", Class: "pci", Mode: ModeVaultToken}},
	})
	if err != nil {
		t.Fatal(err)
	}

	const n = 1000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("4%015d", i)
		present[i] = true
	}
	if _, err := s.ApplyColumn("card_number", values, present); err != nil {
		t.Fatal(err)
	}

	st := s.Stats()
	if st.ValuesSent != n {
		t.Errorf("values_sent = %d, want %d", st.ValuesSent, n)
	}
	if st.VaultMinted != n/10 {
		t.Errorf("values_minted = %d, want %d", st.VaultMinted, n/10)
	}
	if st.VaultLookedUp != n-n/10 {
		t.Errorf("values_looked_up = %d, want %d", st.VaultLookedUp, n-n/10)
	}
	if st.VaultMinted+st.VaultLookedUp != st.ValuesSent {
		t.Errorf("the two halves (%d + %d) do not account for the %d sent",
			st.VaultMinted, st.VaultLookedUp, st.ValuesSent)
	}
}

// Several protected columns normally share one connection, and asking each of
// them would report the run's vault work two or three times over.
func TestSharedVaultIsCountedOnce(t *testing.T) {
	v := &countingVault{reported: true, perCallMintedRatio: 2}
	s, err := New(Options{
		Dataset: "cards", Key: key, Vault: v,
		Columns: []Column{
			{Name: "card_number", Class: "pci", Mode: ModeVaultToken},
			{Name: "alt_card", Class: "pci", Mode: ModeVaultToken},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	const n = 100
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("4%015d", i)
		present[i] = true
	}
	for _, col := range []string{"card_number", "alt_card"} {
		if _, err := s.ApplyColumn(col, values, present); err != nil {
			t.Fatal(err)
		}
	}

	st := s.Stats()
	if want := int64(2 * n); st.ValuesSent != want {
		t.Errorf("values_sent = %d, want %d", st.ValuesSent, want)
	}
	if got, want := st.VaultMinted+st.VaultLookedUp, int64(2*n); got != want {
		t.Errorf("vault accounted for %d values across two columns, want %d "+
			"— one shared client counted more than once", got, want)
	}
}
