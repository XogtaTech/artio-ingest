package tokstage

import (
	"strings"
	"testing"
)

var key = []byte("0123456789abcdef0123456789abcdef") // 32 bytes, AES-256

func stage(t *testing.T, cols ...Column) *Stage {
	t.Helper()
	s, err := New(Options{Dataset: "patients", Columns: cols, Key: key})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestFormatIsPreserved(t *testing.T) {
	s := stage(t, Column{Name: "ssn", Class: "pii", Mode: ModeFPE})
	const in = "962-75-2585"
	got, err := s.Apply("ssn", in)
	if err != nil {
		t.Fatal(err)
	}
	if got == in {
		t.Fatal("the value came back unchanged")
	}
	if len(got) != len(in) {
		t.Errorf("length changed: %q -> %q", in, got)
	}
	for i := range in {
		inDigit := in[i] >= '0' && in[i] <= '9'
		outDigit := got[i] >= '0' && got[i] <= '9'
		if inDigit != outDigit {
			t.Errorf("character class changed at %d: %q -> %q", i, in, got)
		}
		if !inDigit && in[i] != got[i] {
			t.Errorf("separator at %d was altered: %q -> %q", i, in, got)
		}
	}
}

func TestDeterministicWithinAColumn(t *testing.T) {
	s := stage(t, Column{Name: "ssn", Mode: ModeFPE})
	a, _ := s.Apply("ssn", "962-75-2585")
	b, _ := s.Apply("ssn", "962-75-2585")
	if a != b {
		t.Fatalf("same value tokenized two ways: %q then %q", a, b)
	}
	c, _ := s.Apply("ssn", "750-12-3203")
	if a == c {
		t.Fatal("two different values collided")
	}
}

// Linkage is meant to be an explicit opt-in (§4.2). Column scope is the default,
// so the same value in two columns must not tokenize alike.
func TestColumnScopeIsTheDefaultAndSeparatesColumns(t *testing.T) {
	s := stage(t,
		Column{Name: "ssn", Mode: ModeFPE},
		Column{Name: "alt_id", Mode: ModeFPE})
	a, err := s.Apply("ssn", "962-75-2585")
	if err != nil {
		t.Fatal(err)
	}
	b, err := s.Apply("alt_id", "962-75-2585")
	if err != nil {
		t.Fatal(err)
	}
	if a == b {
		t.Fatal("the same value tokenized identically across two columns; " +
			"linkage should require asking for it")
	}
}

func TestSharedScopeLinks(t *testing.T) {
	s := stage(t,
		Column{Name: "ssn", Mode: ModeFPE, TweakScope: "shared"},
		Column{Name: "alt_id", Mode: ModeFPE, TweakScope: "shared"})
	a, _ := s.Apply("ssn", "962-75-2585")
	b, _ := s.Apply("alt_id", "962-75-2585")
	if a != b {
		t.Fatalf("shared scope should link: %q vs %q", a, b)
	}
}

func TestLettersKeepTheirCaseAndPunctuation(t *testing.T) {
	s := stage(t, Column{Name: "email", Mode: ModeFPE})
	const in = "Farid.Sato@example.org"
	got, err := s.Apply("email", in)
	if err != nil {
		t.Fatal(err)
	}
	if got == in {
		t.Fatal("unchanged")
	}
	if len(got) != len(in) {
		t.Fatalf("length changed: %q -> %q", in, got)
	}
	for i := range in {
		switch in[i] {
		case '.', '@':
			if got[i] != in[i] {
				t.Errorf("separator at %d altered: %q -> %q", i, in, got)
			}
		}
	}
	if !strings.ContainsAny(got, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") {
		t.Errorf("uppercase positions were not preserved: %q", got)
	}
}

// A value with too few encryptable characters cannot be encrypted safely, and
// producing something that merely looks encrypted would be worse than failing.
func TestTooShortToEncryptFailsLoudly(t *testing.T) {
	s := stage(t, Column{Name: "initials", Mode: ModeFPE})
	_, err := s.Apply("initials", "AB")
	if err == nil {
		t.Fatal("a two-character value was accepted")
	}
	for _, want := range []string{"minimum", "initials"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error should mention %q: %v", want, err)
		}
	}
}

// The contract says this column is protected. If the stage cannot protect it,
// the run must stop — never write it in the clear.
func TestVaultTokenRefusesRatherThanPassingThrough(t *testing.T) {
	_, err := New(Options{Dataset: "patients", Key: key, Columns: []Column{
		{Name: "card_number", Class: "pci", Mode: ModeVaultToken}}})
	if err == nil {
		t.Fatal("vault-token was accepted without a vault")
	}
	if !strings.Contains(err.Error(), "card_number") {
		t.Errorf("error should name the column: %v", err)
	}
}

func TestModeNoneIsLeftAlone(t *testing.T) {
	s := stage(t,
		Column{Name: "last_name", Class: "pii", Mode: ModeNone},
		Column{Name: "ssn", Mode: ModeFPE})
	if s.Protects("last_name") {
		t.Error("a column declared none should not be transformed")
	}
	got, _ := s.Apply("last_name", "Lovelace")
	if got != "Lovelace" {
		t.Errorf("value changed: %q", got)
	}
}

func TestUnnamedColumnsPassThrough(t *testing.T) {
	s := stage(t, Column{Name: "ssn", Mode: ModeFPE})
	got, err := s.Apply("plan_code", "PLAN9")
	if err != nil || got != "PLAN9" {
		t.Fatalf("got %q, %v", got, err)
	}
}

func TestFPEWithoutAKeyIsRefused(t *testing.T) {
	_, err := New(Options{Dataset: "patients", Columns: []Column{{Name: "ssn", Mode: ModeFPE}}})
	if err == nil {
		t.Fatal("fpe was accepted with no key")
	}
}

func TestStatsRecordWhatHappened(t *testing.T) {
	s := stage(t,
		Column{Name: "ssn", Mode: ModeFPE},
		Column{Name: "last_name", Mode: ModeNone})
	if _, err := s.Apply("ssn", "962-75-2585"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Apply("ssn", ""); err != nil {
		t.Fatal(err)
	}
	st := s.Stats()
	if len(st.FPEColumns) != 1 || st.FPEColumns[0] != "ssn" {
		t.Errorf("fpe columns = %v, want just ssn", st.FPEColumns)
	}
	if st.ValuesTokens != 1 {
		t.Errorf("tokenized = %d, want 1", st.ValuesTokens)
	}
	if st.ValuesEmpty != 1 {
		t.Errorf("empty = %d, want 1", st.ValuesEmpty)
	}
}

// Case-insensitive, because the contract names source columns and engines
// disagree about case.
func TestColumnMatchIgnoresCase(t *testing.T) {
	s := stage(t, Column{Name: "SSN", Mode: ModeFPE})
	if !s.Protects("ssn") {
		t.Fatal("SSN in the contract did not match ssn in the source")
	}
}

// luhnValid checks the trailing digit against the payload, per Luhn.
func luhnValid(digits string) bool {
	sum, double := 0, true
	for i := len(digits) - 2; i >= 0; i-- {
		d := int(digits[i] - '0')
		if double {
			d *= 2
			if d > 9 {
				d -= 9
			}
		}
		sum += d
		double = !double
	}
	return (sum+int(digits[len(digits)-1]-'0'))%10 == 0
}

func TestLuhnPreserved(t *testing.T) {
	s := stage(t, Column{Name: "sin", Class: "pii", Mode: ModeFPE, Luhn: true})
	const in = "046 454 286" // a Luhn-valid SIN-shaped value
	got, err := s.Apply("sin", in)
	if err != nil {
		t.Fatal(err)
	}
	stripped := strings.Map(func(r rune) rune {
		if r == ' ' {
			return -1
		}
		return r
	}, got)
	if !luhnValid(stripped) {
		t.Errorf("tokenized value %q is not Luhn-valid", got)
	}
	if got == in {
		t.Fatal("the value came back unchanged")
	}
}

func TestLuhnColumnRejectsNonDigitValue(t *testing.T) {
	s := stage(t, Column{Name: "sin", Class: "pii", Mode: ModeFPE, Luhn: true})
	if _, err := s.Apply("sin", "12A4"); err == nil {
		t.Fatal("non-digit value accepted for a luhn column")
	}
}

func TestLuhnRefusedOnVaultToken(t *testing.T) {
	_, err := New(Options{Dataset: "patients", Columns: []Column{
		{Name: "pan", Class: "pci", Mode: ModeVaultToken, Luhn: true},
	}})
	if err == nil {
		t.Fatal("luhn on a vault-token column was accepted")
	}
}

func TestPseudonymizeDeterministicAndJoinable(t *testing.T) {
	s := stage(t, Column{Name: "name", Class: "pii", Mode: ModePseudonymize,
		TweakScope: "dataset"})
	a, _ := s.Apply("name", "Raj Patel")
	b, _ := s.Apply("name", "Raj Patel")
	if a != b || a == "Raj Patel" || !strings.HasPrefix(a, "psn_") {
		t.Fatalf("pseudonymize not deterministic/transformed: %q vs %q", a, b)
	}
	// Different values must not collide in the same column.
	c, _ := s.Apply("name", "Mei Chen")
	if c == a {
		t.Fatal("distinct values produced one surrogate")
	}
}

func TestPseudonymizeScopeControlsLinkage(t *testing.T) {
	colScope := stage(t, Column{Name: "email", Class: "pii", Mode: ModePseudonymize,
		TweakScope: "column"})
	dsScope := stage(t, Column{Name: "email", Class: "pii", Mode: ModePseudonymize,
		TweakScope: "dataset"})
	a, _ := colScope.Apply("email", "alice@example.org")
	b, _ := dsScope.Apply("email", "alice@example.org")
	if a == b {
		t.Fatal("column-scoped and dataset-scoped surrogates matched; linkage leaked")
	}
}

func TestMaskKeepsShapeAndTrailing(t *testing.T) {
	s := stage(t, Column{Name: "phone", Class: "pii", Mode: ModeMask,
		MaskKeepLast: 2})
	got, err := s.Apply("phone", "555-867-5309")
	if err != nil {
		t.Fatal(err)
	}
	want := "•••-•••-••09"
	if got != want {
		t.Fatalf("mask got %q want %q", got, want)
	}
	full, _ := stage(t, Column{Name: "phone", Class: "pii", Mode: ModeMask}).
		Apply("phone", "555-1234")
	if full != "•••-••••" {
		t.Fatalf("default mask should hide everything: %q", full)
	}
}

func TestUnknownModeRefusedLoudly(t *testing.T) {
	_, err := New(Options{Dataset: "d", Key: key,
		Columns: []Column{{Name: "x", Class: "pii", Mode: "tokenify"}}})
	if err == nil || !strings.Contains(err.Error(), "unknown mode") {
		t.Fatalf("unknown mode not refused loudly: %v", err)
	}
}

// FPE takes an AES-256 key only. A 128- or 192-bit key would leave long-lived
// tokens with half the strength against a quantum search.
func TestFPEKeyMustBeAES256(t *testing.T) {
	for _, n := range []int{16, 24} {
		_, err := New(Options{Dataset: "patients", Key: make([]byte, n),
			Columns: []Column{{Name: "ssn", Mode: ModeFPE}}})
		if err == nil {
			t.Errorf("a %d-byte fpe key was accepted", n)
		}
	}
	if _, err := New(Options{Dataset: "patients", Key: make([]byte, FPEKeyLen),
		Columns: []Column{{Name: "ssn", Mode: ModeFPE}}}); err != nil {
		t.Errorf("a %d-byte fpe key was refused: %v", FPEKeyLen, err)
	}
}
