package contract

import (
	"testing"
	"time"
)

func addedContract(added ...AddedColumn) *Contract {
	return &Contract{
		Version: 1,
		Name:    "customers",
		Schema:  Schema{Fields: []Field{{Name: "id"}, {Name: "v"}}, Added: added},
		Run:     RunSpec{Flow: FlowExtractIngest},
	}
}

func TestResolvesTheRunReferences(t *testing.T) {
	started := time.Date(2026, 8, 12, 9, 15, 0, 0, time.UTC)
	v := RunValues{StartedAt: started, RunID: "artio-run-abc", ContractName: "customers"}

	for _, tc := range []struct{ in, want string }{
		{"${run.started_at}", "2026-08-12T09:15:00Z"},
		{"${run.date}", "2026-08-12"},
		{"${run.id}", "artio-run-abc"},
		{"${contract.name}", "customers"},
		{"MAINFRAME", "MAINFRAME"},
		{"loaded ${run.date} by ${run.id}", "loaded 2026-08-12 by artio-run-abc"},
	} {
		got, err := v.Resolve(tc.in)
		if err != nil {
			t.Errorf("Resolve(%q): %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("Resolve(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestAnUnknownReferenceIsAnErrorNotLiteralText(t *testing.T) {
	// Left as literal text, every row of every run would carry the string
	// "${run.startd_at}" and nobody would notice until someone tried to use it.
	v := RunValues{StartedAt: time.Now(), RunID: "r", ContractName: "c"}
	if _, err := v.Resolve("${run.startd_at}"); err == nil {
		t.Fatal("a misspelled reference was passed through as text")
	}
}

func TestBadReferenceIsCaughtAtValidation(t *testing.T) {
	// The contract is validated in CI; the run happens at 3am.
	c := addedContract(AddedColumn{Name: "ts", Type: "timestamp", Value: "${run.nope}"})
	err := c.validateAdded()
	if err == nil {
		t.Fatal("unknown reference accepted at validation")
	}
	if !contains(err.Error(), "known:") {
		t.Fatalf("error does not list what is available: %v", err)
	}
}

func TestAddedColumnCannotShadowASourceColumn(t *testing.T) {
	c := addedContract(AddedColumn{Name: "id", Type: "string", Value: "x"})
	if err := c.validateAdded(); err == nil {
		t.Fatal("an added column collided with a source column and was accepted")
	}
}

func TestAddedColumnCannotShadowAnAlias(t *testing.T) {
	c := addedContract(AddedColumn{Name: "ident", Type: "string", Value: "x"})
	c.Schema.Fields[0].Target = "ident"
	if err := c.validateAdded(); err == nil {
		t.Fatal("an added column collided with an aliased destination name")
	}
}

func TestAddedColumnMayTakeASkippedColumnsName(t *testing.T) {
	// A skipped column has no destination column, so the name is free.
	c := addedContract(AddedColumn{Name: "v", Type: "string", Value: "x"})
	c.Schema.Fields[1].Skip = true
	if err := c.validateAdded(); err != nil {
		t.Fatalf("reusing a skipped column's name was rejected: %v", err)
	}
}

func TestAddedColumnTypeMustBeKnown(t *testing.T) {
	c := addedContract(AddedColumn{Name: "x", Type: "decimal", Value: "1"})
	if err := c.validateAdded(); err == nil {
		t.Fatal("an unsupported type was accepted")
	}
}

func TestAddedColumnValueMustBeExplicit(t *testing.T) {
	c := addedContract(AddedColumn{Name: "x", Type: "string", Value: ""})
	if err := c.validateAdded(); err == nil {
		t.Fatal("an empty value was accepted")
	}
}

func TestAddedIsRefusedOnFileSourceFlows(t *testing.T) {
	c := addedContract(AddedColumn{Name: "x", Type: "string", Value: "v"})
	c.Run.Flow = FlowIngestOnly
	if err := c.validateAdded(); err == nil {
		t.Fatal("added columns on ingest-only were accepted")
	}
}

func TestAddedIsNotPartOfTheFingerprint(t *testing.T) {
	// Not a fact about the source, so adding one must not read as source drift.
	plain := addedContract()
	with := addedContract(AddedColumn{Name: "ts", Type: "timestamp", Value: "${run.started_at}"})
	if plain.Fingerprint() != with.Fingerprint() {
		t.Fatal("adding a column changed the source fingerprint")
	}
}

func TestOrdinaryAddedColumnsPass(t *testing.T) {
	c := addedContract(
		AddedColumn{Name: "processed_ts", Type: "timestamp", Value: "${run.started_at}"},
		AddedColumn{Name: "source_system", Type: "string", Value: "MAINFRAME"},
		AddedColumn{Name: "batch_date", Type: "date", Value: "${run.date}"},
	)
	if err := c.validateAdded(); err != nil {
		t.Fatalf("ordinary added columns rejected: %v", err)
	}
}

func TestBusinessDateIsTheControlFilesDayOrTheRuns(t *testing.T) {
	started := time.Date(2026, 9, 4, 0, 12, 0, 0, time.UTC) // just after midnight
	v := RunValues{StartedAt: started, RunID: "r1", ContractName: "card-txn"}
	got, err := v.Resolve("${run.business_date}")
	if err != nil || got != "2026-09-04" {
		t.Fatalf("nobody said: the run's date; got %q %v", got, err)
	}
	v.BusinessDate = "2026-09-03"
	got, err = v.Resolve("${run.business_date}")
	if err != nil || got != "2026-09-03" {
		t.Fatalf("the sender said yesterday; got %q %v", got, err)
	}
	if d, err := NormalizeBusinessDate("20260903"); err != nil || d != "2026-09-03" {
		t.Fatalf("compact form: %q %v", d, err)
	}
	if d, err := NormalizeBusinessDate(" 2026-09-03 "); err != nil || d != "2026-09-03" {
		t.Fatalf("padded: %q %v", d, err)
	}
	if _, err := NormalizeBusinessDate("Sept 3"); err == nil {
		t.Fatal("a date that is not a date must be refused")
	}
	if d, err := NormalizeBusinessDate(""); err != nil || d != "" {
		t.Fatalf("empty means unset: %q %v", d, err)
	}
	if _, ok := KnownRefs[RefBusinessDate]; !ok {
		t.Fatal("the reference must be documented with the others")
	}
}

func TestAQueryMayNameTheBusinessDate(t *testing.T) {
	v := RunValues{StartedAt: time.Date(2026, 9, 8, 1, 0, 0, 0, time.UTC), BusinessDate: "2026-09-07"}
	got, err := v.Resolve("select * from txn where txn_date = date '${run.business_date}'")
	if err != nil || got != "select * from txn where txn_date = date '2026-09-07'" {
		t.Fatalf("%q %v", got, err)
	}
	if _, err := v.Resolve("select ${run.busines_date}"); err == nil {
		t.Fatal("a misspelt reference must be refused")
	}
}

func TestSnapshotPartitionValueDefaultsToTheAddedColumnThenTheBusinessDate(t *testing.T) {
	c := &Contract{}
	c.Destination.Load.Mode = "snapshot"
	c.Destination.Load.PartitionBy = "business_date"
	if got := c.SnapshotPartitionValue(); got != RefBusinessDate {
		t.Fatalf("a source column partitions by the business date: %q", got)
	}
	c.Schema.Added = []AddedColumn{{Name: "business_date", Type: "date", Value: "${run.business_date}"}}
	if got := c.SnapshotPartitionValue(); got != "${run.business_date}" {
		t.Fatalf("the added column's own value: %q", got)
	}
	c.Destination.Load.PartitionValue = "2026-09-01"
	if got := c.SnapshotPartitionValue(); got != "2026-09-01" {
		t.Fatalf("a declared value wins: %q", got)
	}
}
