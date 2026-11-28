package contract

import (
	"strings"
	"testing"
)

func pciColumn(mode TokenMode) *Tokenization {
	return &Tokenization{
		Vault: "vault-prod", FailPolicy: "closed",
		Columns: []TokenColumn{{Name: "card_number", Class: ClassPCI, Mode: mode}},
	}
}

// fpe and pseudonymize are both derived from the value and both rest on key
// custody, so both are downgrades from a vault token and both need a person to
// say so. pseudonymize used to need nothing at all: it validated silently, and
// an author who tried to record the acknowledgement was refused for carrying a
// downgrade block on a column that was not considered downgraded.
func TestPCIKeyedModesRequireAnAcknowledgedDowngrade(t *testing.T) {
	for _, mode := range []TokenMode{ModeFPE, ModePseudonymize} {
		err := pciColumn(mode).Validate()
		if err == nil {
			t.Fatalf("pci running as %s was accepted with no acknowledgement", mode)
		}
		if !strings.Contains(err.Error(), string(mode)) {
			t.Errorf("the refusal for %s does not name the mode: %v", mode, err)
		}
		for _, want := range []string{"acknowledged_by", "descoping: none"} {
			if !strings.Contains(err.Error(), want) {
				t.Errorf("refusal for %s omits %q: %v", mode, want, err)
			}
		}
	}
}

// And the acknowledgement, once given, is accepted for both.
func TestPCIKeyedModesAcceptTheAcknowledgement(t *testing.T) {
	for _, mode := range []TokenMode{ModeFPE, ModePseudonymize} {
		tk := pciColumn(mode)
		tk.Columns[0].DowngradedFrom = ModeVaultToken
		tk.Columns[0].DowngradeReason = "no_licensed_vault"
		tk.Columns[0].Descoping = "none"
		tk.Columns[0].AcknowledgedBy = "a named person"
		tk.Columns[0].AcknowledgedAt = "2026-08-25T00:00:00Z"
		if err := tk.Validate(); err != nil {
			t.Errorf("acknowledged %s downgrade refused: %v", mode, err)
		}
	}
}

// mask destroys the value rather than deriving from it, so it is truncation
// rather than a downgrade — but only at last-four. Above that it is publishing
// most of a card number, and at or above the value's own length the masker
// returned it whole while the lineage still called it masked.
func TestPCIMaskIsTruncationOnlyToLastFour(t *testing.T) {
	tk := pciColumn(ModeMask)
	if err := tk.Validate(); err != nil {
		t.Fatalf("pci mask with keep 0 refused: %v", err)
	}

	tk = pciColumn(ModeMask)
	tk.Columns[0].MaskKeepLast = 4
	if err := tk.Validate(); err != nil {
		t.Fatalf("pci mask keeping last-four refused: %v", err)
	}

	for _, keep := range []int{5, 6, 16, 32} {
		tk = pciColumn(ModeMask)
		tk.Columns[0].MaskKeepLast = keep
		if err := tk.Validate(); err == nil {
			t.Errorf("pci mask keeping the last %d was accepted", keep)
		}
	}
}

// pii is unaffected: it is the ordinary case for these modes and must stay
// cheap, or the block people fill in becomes the block people skip.
func TestPIIKeyedModesNeedNoAcknowledgement(t *testing.T) {
	for _, mode := range []TokenMode{ModeFPE, ModePseudonymize, ModeMask} {
		tk := &Tokenization{
			Vault: "vault-prod", FailPolicy: "closed",
			Columns: []TokenColumn{{Name: "surname", Class: ClassPII, Mode: mode}},
		}
		if mode == ModeMask {
			tk.Columns[0].MaskKeepLast = 8 // above the pci bound, fine for pii
		}
		if err := tk.Validate(); err != nil {
			t.Errorf("pii running as %s refused: %v", mode, err)
		}
	}
}
