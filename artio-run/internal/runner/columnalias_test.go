package runner

import (
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
	"github.com/xogtatech/artio-ingest/artio-run/internal/governance"
)

// A renamed column is the case where column lineage earns its keep: nobody
// reading `customer_id` in the warehouse can see that it came from `CUST-ID` on
// the mainframe, and the derivation is the only thing that says so.

func aliasContract() *contract.Contract {
	return &contract.Contract{
		Schema: contract.Schema{Fields: []contract.Field{
			{Name: "CUST-ID", Type: "display:cat0:x10", Target: "customer_id"},
			{Name: "CARD-NUM", Type: "display:cat0:x19", Target: "card_number"},
			{Name: "branch_code", Type: "display:cat0:x10"},
		}},
		Tokenization: &contract.Tokenization{
			Vault: "vault-prod",
			Columns: []contract.TokenColumn{
				{Name: "CARD-NUM", Class: "pci", Mode: contract.ModeVaultToken},
			},
		},
	}
}

func TestOutputDatasetDescribesTheDestinationInTargetNames(t *testing.T) {
	ds := outputDataset(aliasContract(), contract.LineageRef{Namespace: "iceberg", Name: "raw.customers"})

	got := make([]string, 0, len(ds.Fields))
	for _, f := range ds.Fields {
		got = append(got, f.Name)
	}
	want := []string{"customer_id", "card_number", "branch_code"}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("output fields = %v, want %v", got, want)
		}
	}
}

func TestDerivationCarriesBothNames(t *testing.T) {
	ds := outputDataset(aliasContract(), contract.LineageRef{Namespace: "iceberg", Name: "raw.customers"})

	byOutput := map[string]governance.ColumnDerivation{}
	for _, d := range ds.ColumnDerivations {
		byOutput[d.Output] = d
	}

	d, ok := byOutput["customer_id"]
	if !ok {
		t.Fatalf("no derivation for the renamed column; have %v", byOutput)
	}
	if d.InputField != "CUST-ID" {
		t.Errorf("InputField = %q, want the source name CUST-ID", d.InputField)
	}
}

func TestTokenizationStillMatchesOnTheSourceName(t *testing.T) {
	// Tokenization names source columns — the author is reading the source
	// schema when they classify. If the alias were used to match here, an
	// aliased PCI column would silently lose its masking.
	ds := outputDataset(aliasContract(), contract.LineageRef{Namespace: "iceberg", Name: "raw.customers"})

	for _, d := range ds.ColumnDerivations {
		if d.Output == "card_number" {
			if d.Mode != governance.ColumnVaultToken {
				t.Fatalf("renamed PCI column lost its masking: mode = %v", d.Mode)
			}
			return
		}
	}
	t.Fatal("no derivation for card_number")
}

func TestUnaliasedColumnsAreUnchanged(t *testing.T) {
	ds := outputDataset(aliasContract(), contract.LineageRef{Namespace: "iceberg", Name: "raw.customers"})
	for _, d := range ds.ColumnDerivations {
		if d.Output == "branch_code" {
			if d.InputField != "branch_code" {
				t.Fatalf("unaliased column changed: %+v", d)
			}
			if d.Mode != governance.ColumnPassthrough {
				t.Fatalf("unaliased column mode = %v, want passthrough", d.Mode)
			}
			return
		}
	}
	t.Fatal("no derivation for branch_code")
}

func TestCoverageHoldsWithAliases(t *testing.T) {
	// CheckCoverage asserts every output field has a derivation and every input
	// is referenced. Renaming the output side without renaming the derivations
	// would break exactly this, silently, in the direction of "no lineage".
	c := aliasContract()
	in := lineageDataset(contract.LineageRef{Namespace: "file", Name: "customers.ebcdic"}, c.Schema.Fields)
	out := outputDataset(c, contract.LineageRef{Namespace: "iceberg", Name: "raw.customers"})

	report := governance.CheckCoverage(in, out)
	if len(report.UnmappedOutputs) != 0 {
		t.Errorf("unmapped outputs: %v", report.UnmappedOutputs)
	}
	if len(report.DroppedInputs) != 0 {
		t.Errorf("dropped inputs: %v", report.DroppedInputs)
	}
	if len(report.UnknownSourceFields) != 0 {
		// The failure mode a rename introduces: derivations pointing at input
		// columns that do not exist, because the output name was used to look
		// up the source.
		t.Errorf("derivations point at non-existent inputs: %v", report.UnknownSourceFields)
	}
}
