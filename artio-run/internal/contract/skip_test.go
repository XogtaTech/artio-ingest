package contract

import "testing"

// Skipping a column is easy to get wrong quietly: everything below is accepted
// at author time and only misbehaves at run time, or worse, does not misbehave
// at all and simply means something untrue.

func skipContract(fields ...Field) *Contract {
	return &Contract{
		Version: 1,
		Schema:  Schema{Fields: fields},
		Run:     RunSpec{Flow: FlowExtractIngest},
	}
}

func TestWrittenFieldsExcludesSkipped(t *testing.T) {
	c := skipContract(
		Field{Name: "a"}, Field{Name: "b", Skip: true}, Field{Name: "c"})
	got := c.WrittenFields()
	if len(got) != 2 || got[0].Name != "a" || got[1].Name != "c" {
		t.Fatalf("WrittenFields() = %+v, want a and c", got)
	}
}

func TestSkipIsNotPartOfTheFingerprint(t *testing.T) {
	// The column still exists at the source. The fingerprint's job is to notice
	// when that stops being true, and excluding skipped columns would hide
	// exactly that: a skipped column vanishing upstream would look like nothing
	// had happened.
	plain := skipContract(
		Field{Name: "a", Type: "string"}, Field{Name: "b", Type: "int32"})
	skipped := skipContract(
		Field{Name: "a", Type: "string"}, Field{Name: "b", Type: "int32", Skip: true})
	if plain.Fingerprint() != skipped.Fingerprint() {
		t.Fatal("skipping a column changed the fingerprint")
	}
}

func TestCannotSkipATokenizedColumn(t *testing.T) {
	// The one that reads most innocently. Dropping a PCI column looks like data
	// minimisation, but the contract goes on declaring the column protected, so
	// the evidence bundle asserts a control over a column that is not there.
	c := skipContract(Field{Name: "id"}, Field{Name: "card", Skip: true})
	c.Tokenization = &Tokenization{
		Vault:   "vault-prod",
		Columns: []TokenColumn{{Name: "card", Class: "pci", Mode: ModeVaultToken}},
	}
	err := c.validateSkips()
	if err == nil {
		t.Fatal("skipping a classified column was accepted")
	}
	if !contains(err.Error(), "tokenization") {
		t.Fatalf("error does not mention the classification: %v", err)
	}
}

func TestCannotSkipAMergeKey(t *testing.T) {
	c := skipContract(Field{Name: "id", Skip: true}, Field{Name: "v"})
	c.Destination.Load = LoadSpec{Mode: "upsert", Keys: []string{"id"}}
	if err := c.validateSkips(); err == nil {
		t.Fatal("skipping a merge key was accepted")
	}
}

func TestCannotSkipTheWatermarkColumn(t *testing.T) {
	c := skipContract(Field{Name: "ts", Skip: true}, Field{Name: "v"})
	c.Extract.WatermarkColumn = "ts"
	if err := c.validateSkips(); err == nil {
		t.Fatal("skipping the watermark column was accepted")
	}
}

func TestCannotSkipAColumnADQRuleChecks(t *testing.T) {
	c := skipContract(Field{Name: "email", Skip: true}, Field{Name: "v"})
	c.DQ = DQ{Rules: []Rule{{Check: "not_null", Column: "email"}}}
	if err := c.validateSkips(); err == nil {
		t.Fatal("skipping a DQ-checked column was accepted")
	}
}

func TestCannotSkipEveryColumn(t *testing.T) {
	c := skipContract(Field{Name: "a", Skip: true}, Field{Name: "b", Skip: true})
	if err := c.validateSkips(); err == nil {
		t.Fatal("skipping every column was accepted")
	}
}

func TestSkipIsRefusedOnFileSourceFlows(t *testing.T) {
	// Same constraint as an alias: artio-load adds the source files to the
	// table without opening them, so a column cannot be left out of them.
	c := skipContract(Field{Name: "a", Skip: true}, Field{Name: "b"})
	c.Run.Flow = FlowIngestOnly
	err := c.validateSkips()
	if err == nil {
		t.Fatal("skip on ingest-only was accepted")
	}
	if !contains(err.Error(), "no step that writes") {
		t.Fatalf("error does not explain why: %v", err)
	}
}

func TestOrdinarySkipsPass(t *testing.T) {
	c := skipContract(
		Field{Name: "id"}, Field{Name: "notes", Skip: true}, Field{Name: "v"})
	c.Destination.Load = LoadSpec{Mode: "upsert", Keys: []string{"id"}}
	if err := c.validateSkips(); err != nil {
		t.Fatalf("ordinary skip rejected: %v", err)
	}
}

func TestASkippedColumnCannotCollideOnTheDestination(t *testing.T) {
	// A skipped column has no destination column, so an alias elsewhere may
	// legitimately take the name it would have used.
	c := skipContract(
		Field{Name: "legacy_id", Skip: true},
		Field{Name: "new_id", Target: "legacy_id"})
	if err := c.validateTargetNames(); err != nil {
		t.Fatalf("alias reusing a skipped column's name was rejected: %v", err)
	}
}
