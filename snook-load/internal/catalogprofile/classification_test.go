package catalogprofile

import (
	"strings"
	"testing"
)

func TestEveryIcebergProviderCarriesProperties(t *testing.T) {
	for _, p := range []string{"", "rest", "polaris", "unity", "glue", "hive", "sql"} {
		if !Classification(p).Properties {
			t.Errorf("provider %q reports no property support", p)
		}
	}
}

func TestCatalogsWithNativeColumnMetadataNameTheAPI(t *testing.T) {
	// Both are written now, through an API that is not the Iceberg catalog
	// protocol. Naming it keeps the distinction visible: a table property and
	// a column tag are not the same thing, and only one of them is what an
	// access policy binds to.
	for _, p := range []string{"unity", "glue"} {
		s := Classification(p)
		if !s.NativeColumnTags {
			t.Errorf("%s: expected native column metadata to be acknowledged", p)
		}
		if s.NativeVia == "" {
			t.Errorf("%s: does not name the API that carries it", p)
		}
	}
}

func TestUnityExplainsWhatIsMissingWhenUnconfigured(t *testing.T) {
	// Unity needs credentials this platform cannot infer, so the note is
	// printed when they are absent. Glue uses the default AWS chain, which is
	// already required for the S3 paths, so it has nothing extra to say.
	if Classification("unity").Note == "" {
		t.Error("unity: nothing tells the operator what is missing")
	}
	if note := Classification("glue").Note; note != "" {
		t.Errorf("glue: unexpected note %q — credentials come from the AWS chain", note)
	}
}

func TestPolarisHasNoUnwrittenColumnTagAPI(t *testing.T) {
	// Polaris governs by grants over catalogs, namespaces and tables rather
	// than by column tags, so there is no better home being skipped — and
	// claiming there is would send someone looking for an API to configure.
	s := Classification("polaris")
	if s.NativeColumnTags {
		t.Error("polaris should not claim an unwritten column-tag API")
	}
	if s.Note != "" {
		t.Errorf("polaris should have nothing to apologise for, got %q", s.Note)
	}
}

func TestUnknownProviderCarriesNothing(t *testing.T) {
	if Classification("nosuchcatalog").Properties {
		t.Fatal("an unknown provider claimed property support")
	}
}

func TestPropertiesAreDeterministic(t *testing.T) {
	// An unchanged contract must not produce a table update that looks like a
	// change: the table history is where people look to answer "when did this
	// change".
	cols := []Column{
		{Name: "sin", Class: "pii", Mode: "fpe"},
		{Name: "card_number", Class: "pci", Mode: "vault-token"},
	}
	a := Properties("customers", cols)
	reversed := []Column{cols[1], cols[0]}
	b := Properties("customers", reversed)

	if len(a) != len(b) {
		t.Fatalf("different sizes: %d vs %d", len(a), len(b))
	}
	for k, v := range a {
		if b[k] != v {
			t.Errorf("%s: %q vs %q", k, v, b[k])
		}
	}
}

func TestPerColumnAndSummaryProperties(t *testing.T) {
	props := Properties("customers", []Column{
		{Name: "card_number", Class: "pci", Mode: "vault-token"},
		{Name: "first_name", Class: "pii", Mode: "none"},
		{Name: "sin", Class: "pii", Mode: "fpe"},
	})
	if got := props[PropertyPrefix+"column.card_number"]; got != "pci:vault-token" {
		t.Errorf("per-column property = %q", got)
	}
	if got := props[PropertyPrefix+"columns"]; got != "card_number,first_name,sin" {
		t.Errorf("column list = %q", got)
	}
	// The question people actually ask of a table.
	if got := props[PropertyPrefix+"unprotected"]; got != "first_name" {
		t.Errorf("unprotected list = %q, want first_name", got)
	}
	if props[PropertyPrefix+"contract"] != "customers" {
		t.Error("contract name not recorded")
	}
}

func TestUnprotectedIsAlwaysWrittenEvenWhenEmpty(t *testing.T) {
	// Omitting it would let a previously non-empty value go stale, leaving the
	// table claiming unprotected columns it no longer has.
	props := Properties("c", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})
	got, present := props[PropertyPrefix+"unprotected"]
	if !present {
		t.Fatal("the unprotected summary was omitted")
	}
	if got != "" {
		t.Fatalf("unprotected = %q, want empty", got)
	}
}

func TestSummariesAreNeverTombstoned(t *testing.T) {
	// They are rewritten in full on every publish, so they cannot go stale —
	// and tombstoning one would put the word "declassified" where a list of
	// column names belongs.
	current := Properties("customers", []Column{{Name: "notes", Class: "pii", Mode: "none"}})
	desired := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})
	for key := range Stale(current, desired) {
		if !strings.HasPrefix(key, ColumnPrefix) {
			t.Errorf("tombstoned a summary property: %s", key)
		}
	}
}

func TestNoClassificationWritesNothing(t *testing.T) {
	if got := Properties("c", nil); len(got) != 0 {
		t.Fatalf("wrote %d properties for an unclassified contract", len(got))
	}
}

func TestEveryPropertyIsNamespaced(t *testing.T) {
	// So the set can be found, updated and removed without touching anything
	// else somebody put on the table.
	props := Properties("c", []Column{{Name: "a", Class: "pii", Mode: "fpe"}})
	for k := range props {
		if !strings.HasPrefix(k, PropertyPrefix) {
			t.Errorf("property %q escapes the namespace", k)
		}
	}
}

func TestParseColumns(t *testing.T) {
	got, err := ParseColumns("card_number=pci:vault-token,first_name=pii:none")
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	if len(got) != 2 || got[0].Name != "card_number" || got[1].Mode != "none" {
		t.Fatalf("parsed %+v", got)
	}
	if got[0].Protected() != true || got[1].Protected() != false {
		t.Error("Protected() disagrees with the modes")
	}
}

func TestParseColumnsRejectsMalformed(t *testing.T) {
	for _, bad := range []string{"card_number", "card_number=pci", "=pci:fpe"} {
		if _, err := ParseColumns(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}

func TestUnchangedClassificationIsNotAChange(t *testing.T) {
	// The bug this replaces: a write timestamp lived in Properties, so the
	// desired map differed on every run, every run committed, and the
	// "unchanged" path could never be reached.
	cols := []Column{{Name: "sin", Class: "pii", Mode: "fpe"}}
	desired := Properties("customers", cols)
	current := map[string]string{
		UpdatedAtKey:   "2026-01-01T00:00:00Z",
		"write.format": "parquet",
	}
	for k, v := range desired {
		current[k] = v
	}
	if Changed(current, desired) {
		t.Fatal("an unchanged classification was reported as a change")
	}
}

func TestAChangedModeIsAChange(t *testing.T) {
	desired := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "none"}})
	current := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})
	if !Changed(current, desired) {
		t.Fatal("protection changing from fpe to none went unnoticed")
	}
}

func TestDeclassifyingAColumnIsAChange(t *testing.T) {
	// The direction that is easy to miss: nothing in the desired map differs,
	// there is simply less of it.
	current := Properties("customers", []Column{
		{Name: "sin", Class: "pii", Mode: "fpe"},
		{Name: "notes", Class: "pii", Mode: "none"},
	})
	desired := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})
	if !Changed(current, desired) {
		t.Fatal("a declassified column went unnoticed")
	}
}

func TestStaleClearsOnlyDroppedNamespacedProperties(t *testing.T) {
	current := Properties("customers", []Column{
		{Name: "sin", Class: "pii", Mode: "fpe"},
		{Name: "notes", Class: "pii", Mode: "none"},
	})
	current["write.format"] = "parquet" // somebody else's property
	current[UpdatedAtKey] = "2026-01-01T00:00:00Z"
	desired := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})

	stale := Stale(current, desired)
	if _, present := stale[ColumnPrefix+"notes"]; !present {
		t.Error("the declassified column's property was not cleared")
	}
	if _, present := stale["write.format"]; present {
		t.Error("cleared a property this platform does not own")
	}
	if _, present := stale[UpdatedAtKey]; present {
		t.Error("cleared its own timestamp")
	}
	for key, value := range stale {
		if value != Declassified {
			t.Errorf("%s: stale properties must be tombstoned, got %q", key, value)
		}
	}
}

func TestATombstoneIsNotRewrittenForever(t *testing.T) {
	// Otherwise every run after a declassification would look like a change,
	// and the table history would fill with commits that changed nothing.
	desired := Properties("customers", []Column{{Name: "sin", Class: "pii", Mode: "fpe"}})
	current := map[string]string{}
	for k, v := range desired {
		current[k] = v
	}
	current[ColumnPrefix+"notes"] = Declassified

	if Changed(current, desired) {
		t.Error("an existing tombstone was treated as a change")
	}
	if len(Stale(current, desired)) != 0 {
		t.Error("an existing tombstone was rewritten")
	}
}
