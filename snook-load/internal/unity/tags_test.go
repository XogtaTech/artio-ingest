package unity

import (
	"strings"
	"testing"
)

func TestTagValuesAreNormalisedForUnity(t *testing.T) {
	// The one that would have failed on first contact. Unity prohibits `-` in
	// tag values, and this platform's own protection mode is spelled
	// `vault-token`, so the obvious value is rejected outright.
	tags, err := Column{Name: "card_number", Class: "pci", Mode: "vault-token"}.Tags()
	if err != nil {
		t.Fatalf("tags: %v", err)
	}
	if got := tags[ProtectionKey]; got != "vault_token" {
		t.Fatalf("protection = %q, want vault_token", got)
	}
	if got := tags[ClassKey]; got != "pci" {
		t.Fatalf("class = %q", got)
	}
}

func TestContractNameIsNormalised(t *testing.T) {
	// Contract names routinely contain hyphens.
	tags, err := Column{
		Name: "a", Class: "pii", Mode: "fpe", Contract: "customers-ebcdic",
	}.Tags()
	if err != nil {
		t.Fatalf("tags: %v", err)
	}
	if got := tags[ContractKey]; got != "customers_ebcdic" {
		t.Fatalf("contract = %q, want customers_ebcdic", got)
	}
}

func TestNoProhibitedCharacterSurvives(t *testing.T) {
	tags, err := Column{
		Name: "a", Class: "p.c,i", Mode: "a-b=c/d:e", Contract: "x y",
	}.Tags()
	if err != nil {
		t.Fatalf("tags: %v", err)
	}
	for key, value := range tags {
		if strings.ContainsAny(value, ".,-=/:") {
			t.Errorf("%s = %q still carries a prohibited character", key, value)
		}
		if strings.TrimSpace(value) != value {
			t.Errorf("%s = %q has surrounding space", key, value)
		}
	}
}

func TestProtectionIsTaggedEvenWhenNone(t *testing.T) {
	// Both directions need the key present rather than inferred from absence:
	// a mask policy over pii wants to skip already-tokenized columns, and a
	// reviewer looking for exposure wants exactly the opposite.
	tags, err := Column{Name: "first_name", Class: "pii", Mode: "none"}.Tags()
	if err != nil {
		t.Fatalf("tags: %v", err)
	}
	if tags[ProtectionKey] != "none" {
		t.Fatalf("protection = %q, want none", tags[ProtectionKey])
	}
}

func TestAValueThatNormalisesToNothingIsAnError(t *testing.T) {
	// An empty tag value would read as "no protection recorded" rather than
	// "the value could not be represented".
	if _, err := (Column{Name: "a", Class: "pii", Mode: "-.-"}).Tags(); err == nil {
		t.Fatal("a value that normalises to nothing was accepted")
	}
}

func TestEntityNameIsFourParts(t *testing.T) {
	got, err := EntityName("main.raw.customers", "card_number")
	if err != nil {
		t.Fatalf("entity name: %v", err)
	}
	if got != "main.raw.customers.card_number" {
		t.Fatalf("entity = %q", got)
	}
}

func TestATwoPartTableIsRefusedRatherThanGuessed(t *testing.T) {
	// Guessing a catalog would tag a column in whichever catalog happens to
	// have the same schema and table name. A policy binding to that tag would
	// then protect the wrong data while appearing to work.
	_, err := EntityName("raw.customers", "card_number")
	if err == nil {
		t.Fatal("a two-part table was accepted")
	}
	if !strings.Contains(err.Error(), "catalog.schema.table") {
		t.Fatalf("error does not say what is needed: %v", err)
	}
}

func TestEntityNamePartsAreValidated(t *testing.T) {
	for _, bad := range []string{"main.raw.cust omers", "main.raw.cust`omers", "1.raw.t"} {
		if _, err := EntityName(bad, "col"); err == nil {
			t.Errorf("table %q was accepted", bad)
		}
	}
	if _, err := EntityName("main.raw.t", "col umn"); err == nil {
		t.Error("an invalid column name was accepted")
	}
}

func TestTagKeysAreStable(t *testing.T) {
	// Clearing a declassified column depends on this list covering everything
	// this platform ever sets; a key missing here would linger forever.
	keys := TagKeys()
	want := map[string]bool{ClassKey: true, ProtectionKey: true, ContractKey: true}
	if len(keys) != len(want) {
		t.Fatalf("TagKeys() = %v", keys)
	}
	for _, k := range keys {
		if !want[k] {
			t.Errorf("unexpected key %q", k)
		}
	}
}

func TestTagKeysContainNoProhibitedCharacters(t *testing.T) {
	for _, key := range TagKeys() {
		if strings.ContainsAny(key, ".,-=/:") {
			t.Errorf("tag key %q carries a character Unity prohibits", key)
		}
		if len(key) > MaxKeyLength {
			t.Errorf("tag key %q exceeds %d characters", key, MaxKeyLength)
		}
	}
}
