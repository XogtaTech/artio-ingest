package glue

import "testing"

func TestApplyKeepsParametersThisPlatformDoesNotOwn(t *testing.T) {
	// The one that makes this feature destructive if it is wrong. Glue's
	// UpdateTable replaces the whole table definition, so anything dropped
	// from the map on the way through is deleted from the catalog — and other
	// tools put comments, data-quality annotations and lineage hints here.
	existing := map[string]string{
		"comment":                 "customer surrogate key",
		"dq.completeness":         "0.99",
		"another.tool/annotation": "keep me",
	}
	got := Apply(existing, &Column{Name: "id", Class: "pii", Mode: "fpe"})
	for key, value := range existing {
		if got[key] != value {
			t.Errorf("%s: dropped or changed (%q -> %q)", key, value, got[key])
		}
	}
}

func TestApplyWritesTheClassification(t *testing.T) {
	got := Apply(nil, &Column{
		Name: "card_number", Class: "pci", Mode: "vault-token", Contract: "customers-ebcdic",
	})
	if got[ClassKey] != "pci" {
		t.Errorf("class = %q", got[ClassKey])
	}
	// Unlike Unity's tags, Glue takes the value as written, so what is in the
	// catalog matches what is in the contract.
	if got[ProtectionKey] != "vault-token" {
		t.Errorf("protection = %q, want vault-token verbatim", got[ProtectionKey])
	}
	if got[ContractKey] != "customers-ebcdic" {
		t.Errorf("contract = %q", got[ContractKey])
	}
}

func TestApplyReplacesAStaleClassification(t *testing.T) {
	existing := map[string]string{
		ClassKey: "pii", ProtectionKey: "fpe", "comment": "keep",
	}
	got := Apply(existing, &Column{Name: "c", Class: "pci", Mode: "vault-token"})
	if got[ClassKey] != "pci" || got[ProtectionKey] != "vault-token" {
		t.Fatalf("stale classification survived: %v", got)
	}
	if got["comment"] != "keep" {
		t.Error("unrelated parameter lost")
	}
}

func TestApplyRemovesTheClassificationWhenDeclassified(t *testing.T) {
	// Glue can genuinely delete a key, so unlike the Iceberg property path
	// there is no reason to leave a tombstone: a stale artio.class = pii would
	// keep describing a classification the contract has dropped.
	existing := map[string]string{
		ClassKey: "pii", ProtectionKey: "none", ContractKey: "c", "comment": "keep",
	}
	got := Apply(existing, nil)
	for _, key := range []string{ClassKey, ProtectionKey, ContractKey} {
		if _, present := got[key]; present {
			t.Errorf("%s survived declassification", key)
		}
	}
	if got["comment"] != "keep" {
		t.Error("unrelated parameter lost while declassifying")
	}
}

func TestChangedDetectsAdditionRemovalAndEdit(t *testing.T) {
	base := map[string]string{ClassKey: "pii", "comment": "x"}
	if Changed(base, map[string]string{ClassKey: "pii", "comment": "x"}) {
		t.Error("identical maps reported as changed")
	}
	if !Changed(base, map[string]string{ClassKey: "pci", "comment": "x"}) {
		t.Error("an edited value went unnoticed")
	}
	if !Changed(base, map[string]string{ClassKey: "pii"}) {
		t.Error("a removed key went unnoticed")
	}
	if !Changed(base, map[string]string{ClassKey: "pii", "comment": "x", "new": "y"}) {
		t.Error("an added key went unnoticed")
	}
}

func TestApplyOnAnUnclassifiedColumnWithNothingToRemoveIsANoOp(t *testing.T) {
	existing := map[string]string{"comment": "x"}
	got := Apply(existing, nil)
	if Changed(existing, got) {
		t.Fatalf("a no-op produced a change: %v -> %v", existing, got)
	}
}

func TestDescribeIsSorted(t *testing.T) {
	a := Describe([]Column{
		{Name: "sin", Class: "pii", Mode: "fpe"},
		{Name: "card", Class: "pci", Mode: "vault-token"},
	})
	b := Describe([]Column{
		{Name: "card", Class: "pci", Mode: "vault-token"},
		{Name: "sin", Class: "pii", Mode: "fpe"},
	})
	if a != b {
		t.Fatalf("description varies with input order:\n%s\n%s", a, b)
	}
}
