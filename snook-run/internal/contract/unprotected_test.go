package contract

import "testing"

// Classification and protection are different questions. A column can be PII
// and carried in the clear — a person's name is the obvious case — and the
// contract has to be able to say so, or it under-reports where personal data
// lives.

func tokenized(cols ...TokenColumn) *Tokenization {
	return &Tokenization{Vault: "vault-prod", FailPolicy: "closed", Columns: cols}
}

func TestPIICanBeClassifiedWithoutProtection(t *testing.T) {
	tk := tokenized(
		TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeNone},
		TokenColumn{Name: "last_name", Class: ClassPII, Mode: ModeNone},
		TokenColumn{Name: "sin", Class: ClassPII, Mode: ModeFPE},
	)
	if err := tk.Validate(); err != nil {
		t.Fatalf("unprotected PII rejected: %v", err)
	}
}

func TestUnprotectedColumnsAreReportable(t *testing.T) {
	// The list an assessor asks for first, and the one a contract cannot
	// produce if declining protection is expressed by omission.
	tk := tokenized(
		TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeNone},
		TokenColumn{Name: "sin", Class: ClassPII, Mode: ModeFPE},
	)
	got := tk.UnprotectedColumns()
	if len(got) != 1 || got[0].Name != "first_name" {
		t.Fatalf("UnprotectedColumns() = %+v, want just first_name", got)
	}
	if len(tk.ClassifiedColumns()) != 2 {
		t.Fatal("ClassifiedColumns() should cover protected and unprotected alike")
	}
	if len(tk.MaskedColumns()) != 1 {
		t.Fatalf("MaskedColumns() = %v, want just sin", tk.MaskedColumns())
	}
}

func TestUnprotectedColumnDoesNotMask(t *testing.T) {
	col := TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeNone}
	if col.Masks() {
		t.Fatal("an unprotected column reported itself as masked")
	}
}

func TestOmittedModeStillDefaultsToProtection(t *testing.T) {
	// Silence must keep meaning "protect it". Declining protection is always
	// something somebody typed.
	tk := tokenized(
		TokenColumn{Name: "card", Class: ClassPCI},
		TokenColumn{Name: "sin", Class: ClassPII},
	)
	tk.applyDefaults()
	if tk.Columns[0].Mode != ModeVaultToken {
		t.Errorf("pci with no mode became %q, want vault-token", tk.Columns[0].Mode)
	}
	if tk.Columns[1].Mode != ModeFPE {
		t.Errorf("pii with no mode became %q, want fpe", tk.Columns[1].Mode)
	}
}

func TestExplicitNoneSurvivesDefaulting(t *testing.T) {
	tk := tokenized(TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeNone})
	tk.applyDefaults()
	if tk.Columns[0].Mode != ModeNone {
		t.Fatalf("explicit none was overwritten with %q", tk.Columns[0].Mode)
	}
}

func TestUnprotectedPCINeedsAcknowledgement(t *testing.T) {
	// Unprotected cardholder data is the thing this platform exists to
	// prevent, so it gets the same treatment as an fpe downgrade.
	tk := tokenized(TokenColumn{Name: "card", Class: ClassPCI, Mode: ModeNone})
	err := tk.Validate()
	if err == nil {
		t.Fatal("unprotected PCI was accepted with no acknowledgement")
	}
	for _, want := range []string{"acknowledged_by", "unprotected_reason", "descoping"} {
		if !contains(err.Error(), want) {
			t.Errorf("error does not name %s: %v", want, err)
		}
	}
}

func TestAcknowledgedUnprotectedPCIPasses(t *testing.T) {
	tk := tokenized(TokenColumn{
		Name: "card", Class: ClassPCI, Mode: ModeNone,
		Descoping:         "none",
		UnprotectedReason: "legacy reconciliation feed, remediation tracked in RISK-4412",
		AcknowledgedBy:    "a.patel",
		AcknowledgedAt:    "2026-08-12T09:00:00Z",
	})
	if err := tk.Validate(); err != nil {
		t.Fatalf("acknowledged unprotected PCI rejected: %v", err)
	}
}

func TestUnknownModeIsStillRejected(t *testing.T) {
	tk := tokenized(TokenColumn{Name: "x", Class: ClassPII, Mode: "plaintext"})
	if err := tk.Validate(); err == nil {
		t.Fatal("an invented mode was accepted")
	}
}

func TestTweakScopeStillOnlyAppliesToFPE(t *testing.T) {
	tk := tokenized(TokenColumn{
		Name: "first_name", Class: ClassPII, Mode: ModeNone, TweakScope: ScopeColumn})
	if err := tk.Validate(); err == nil {
		t.Fatal("tweak_scope on an unprotected column was accepted")
	}
}
