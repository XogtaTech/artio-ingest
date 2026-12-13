package runner

import "testing"

import "github.com/xogtatech/artio-ingest/artio-run/internal/contract"

// §4.4 point 5: a downgraded PCI column and a chosen-FPE PII column look
// identical to a naive `mode: fpe` check and mean entirely different things.
// The manifest has to tell them apart on every run, because the compliance
// posture is a standing fact rather than something settled at authoring.
func TestProtectionSeparatesDowngradedPCIFromChosenFPE(t *testing.T) {
	c := testContract(contract.FlowIngestOnly, "/land/x.parquet")
	c.Tokenization = &contract.Tokenization{
		Vault: "vault-prod",
		Columns: []contract.TokenColumn{
			{Name: "phone", Class: "pii", Mode: contract.ModeFPE},
			{Name: "card_number", Class: "pci", Mode: contract.ModeFPE,
				DowngradedFrom:  contract.ModeVaultToken,
				DowngradeReason: "no_licensed_vault", Descoping: "none",
				AcknowledgedBy: "data-owner", AcknowledgedAt: "2026-08-15T00:00:00Z"},
			{Name: "last_name", Class: "pii", Mode: contract.ModeNone},
		},
	}

	p := summarizeProtection(c)
	if p == nil {
		t.Fatal("no protection summary")
	}
	if len(p.FPE) != 1 || p.FPE[0] != "phone" {
		t.Errorf("chosen-FPE = %v, want [phone]", p.FPE)
	}
	if len(p.DowngradedPCI) != 1 || p.DowngradedPCI[0].Name != "card_number" {
		t.Fatalf("downgraded = %+v, want card_number", p.DowngradedPCI)
	}
	if !p.NotPCIDescoped {
		t.Error("a downgraded PCI column means this run is not PCI-descoped")
	}
	got := p.DowngradedPCI[0]
	if got.AcknowledgedBy != "data-owner" || got.AcknowledgedAt == "" {
		t.Errorf("the acknowledgement is the evidence and must be carried: %+v", got)
	}
	if len(p.InTheClear) != 1 || p.InTheClear[0] != "last_name" {
		t.Errorf("classified-unprotected = %v, want [last_name]", p.InTheClear)
	}
	// Declaring protection and applying it are different facts, and the
	// manifest must not let the first be read as the second.
	if p.Applied {
		t.Error("no tokenization stage ran, so applied must be false")
	}
	if p.Note == "" {
		t.Error("an unapplied declaration should say so in words, not just a flag")
	}
}

func TestProtectionAbsentWhenNothingIsClassified(t *testing.T) {
	if p := summarizeProtection(testContract(contract.FlowIngestOnly, "/land/x.parquet")); p != nil {
		t.Fatalf("want no summary for a contract with no tokenization: %+v", p)
	}
}

func TestVaultTokenIsNotConfusedWithADowngrade(t *testing.T) {
	c := testContract(contract.FlowIngestOnly, "/land/x.parquet")
	c.Tokenization = &contract.Tokenization{
		Vault: "vault-prod",
		Columns: []contract.TokenColumn{{Name: "card_number", Class: "pci",
			Mode: contract.ModeVaultToken}},
	}
	p := summarizeProtection(c)
	if len(p.VaultToken) != 1 || len(p.DowngradedPCI) != 0 {
		t.Fatalf("a licensed PCI column is not a downgrade: %+v", p)
	}
	if p.NotPCIDescoped {
		t.Error("vault-token is the descoping mode; this run is descoped")
	}
}
