package contract

import (
	"strings"
	"testing"
)

func validBlock() *Tokenization {
	return &Tokenization{
		Vault:      "vault-prod",
		FailPolicy: "closed",
		Columns: []TokenColumn{
			{Name: "card_number", Class: ClassPCI},
			{Name: "sin", Class: ClassPII, TweakScope: ScopeColumn},
		},
		DLP: &DLP{LuhnScan: "fail"},
	}
}

func TestClassDrivesTheDefaultMode(t *testing.T) {
	block := validBlock()
	block.applyDefaults()

	if block.Columns[0].Mode != ModeVaultToken {
		t.Errorf("pci default mode = %q, want vault-token", block.Columns[0].Mode)
	}
	if block.Columns[1].Mode != ModeFPE {
		t.Errorf("pii default mode = %q, want fpe", block.Columns[1].Mode)
	}
	if err := block.Validate(); err != nil {
		t.Fatalf("valid block rejected: %v", err)
	}
}

// TestSilentDowngradeIsRejected is the Go half of ui-integration-design.md §4.4
// point 4. The JSON Schema rejects this document; so must the engine, or
// hand-editing the YAML past the UI still gets a run.
func TestSilentDowngradeIsRejected(t *testing.T) {
	block := &Tokenization{
		Vault:      "vault-none",
		FailPolicy: "closed",
		Columns: []TokenColumn{
			{Name: "card_number", Class: ClassPCI, Mode: ModeFPE, TweakScope: ScopeColumn},
		},
	}
	block.applyDefaults()

	err := block.Validate()
	if err == nil {
		t.Fatal("a pci column running as fpe with no downgrade block was accepted")
	}
	// The message has to say what is actually at stake, not just "invalid".
	if !strings.Contains(err.Error(), "NOT PCI-descoped") {
		t.Errorf("error does not explain the consequence: %v", err)
	}
}

func TestAcknowledgedDowngradeIsAccepted(t *testing.T) {
	block := &Tokenization{
		Vault:      "vault-none",
		FailPolicy: "closed",
		Columns: []TokenColumn{{
			Name: "card_number", Class: ClassPCI, Mode: ModeFPE, TweakScope: ScopeColumn,
			DowngradedFrom: ModeVaultToken, DowngradeReason: "no_licensed_vault",
			Descoping: "none", AcknowledgedBy: "data-owner@example.com",
			AcknowledgedAt: "2026-08-12T14:22:00Z",
		}},
	}
	block.applyDefaults()
	if err := block.Validate(); err != nil {
		t.Fatalf("a fully acknowledged downgrade was rejected: %v", err)
	}
}

// TestPartialAcknowledgementIsRejected: a downgrade with no identity against it
// is an unattributed risk, not a transferred one.
func TestPartialAcknowledgementIsRejected(t *testing.T) {
	for _, drop := range []string{"acknowledged_by", "acknowledged_at", "descoping", "downgrade_reason"} {
		col := TokenColumn{
			Name: "card_number", Class: ClassPCI, Mode: ModeFPE,
			DowngradedFrom: ModeVaultToken, DowngradeReason: "no_licensed_vault",
			Descoping: "none", AcknowledgedBy: "someone", AcknowledgedAt: "2026-08-12T14:22:00Z",
		}
		switch drop {
		case "acknowledged_by":
			col.AcknowledgedBy = ""
		case "acknowledged_at":
			col.AcknowledgedAt = ""
		case "descoping":
			col.Descoping = ""
		case "downgrade_reason":
			col.DowngradeReason = ""
		}
		block := &Tokenization{Vault: "v", FailPolicy: "closed", Columns: []TokenColumn{col}}
		if err := block.Validate(); err == nil {
			t.Errorf("downgrade missing %s was accepted", drop)
		}
	}
}

// TestStrayDowngradeBlockIsRejected: downgrade fields on a column that is not
// downgraded are noise at best and a false audit record at worst.
func TestStrayDowngradeBlockIsRejected(t *testing.T) {
	block := &Tokenization{
		Vault: "v", FailPolicy: "closed",
		Columns: []TokenColumn{{
			Name: "sin", Class: ClassPII, Mode: ModeFPE,
			Descoping: "none", AcknowledgedBy: "someone",
		}},
	}
	if err := block.Validate(); err == nil {
		t.Error("a non-downgraded column carrying a downgrade block was accepted")
	}
}

func TestTweakScopeIsFPEOnly(t *testing.T) {
	block := &Tokenization{
		Vault: "v", FailPolicy: "closed",
		Columns: []TokenColumn{{
			Name: "card_number", Class: ClassPCI, Mode: ModeVaultToken, TweakScope: ScopeColumn,
		}},
	}
	if err := block.Validate(); err == nil {
		t.Error("tweak_scope on a vault-token column was accepted; it is meaningless there")
	}
}

// TestDuplicateColumnIsRejected: two entries for one column are two different
// answers to "how is this protected", and whichever loses is silent.
func TestDuplicateColumnIsRejected(t *testing.T) {
	block := &Tokenization{
		Vault: "v", FailPolicy: "closed",
		Columns: []TokenColumn{
			{Name: "card_number", Class: ClassPCI, Mode: ModeVaultToken},
			{Name: "card_number", Class: ClassPII, Mode: ModeFPE},
		},
	}
	if err := block.Validate(); err == nil {
		t.Error("a duplicated column name was accepted")
	}
}

func TestFailPolicyHasOneValue(t *testing.T) {
	for _, policy := range []string{"open", "warn", "fallback"} {
		block := validBlock()
		block.FailPolicy = policy
		if err := block.Validate(); err == nil {
			t.Errorf("fail_policy %q was accepted; there is no open setting", policy)
		}
	}
}

func TestAbsentBlockIsLegal(t *testing.T) {
	var block *Tokenization
	if err := block.Validate(); err != nil {
		t.Errorf("a contract that protects nothing should be legal: %v", err)
	}
	if block.MaskedColumns() != nil {
		t.Error("nil block reported masked columns")
	}
}

func TestMaskedColumnsMatchesTheDeclaration(t *testing.T) {
	block := validBlock()
	block.applyDefaults()
	masked := block.MaskedColumns()
	if len(masked) != 2 {
		t.Fatalf("masked = %v, want both columns", masked)
	}
}
