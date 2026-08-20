package contract

import (
	"strings"
	"testing"
)

// A contract that says nothing about flows writes straight to the destination.
//
// The staged shape was the default because it was once the only shape, from
// when the stages ran on different machines. On one host it is a full write and
// a full read of the whole dataset, plus a second hash pass, to hand bytes
// between two processes that could have shared them. Staging is asked for now.
func TestStagingIsAskedForRatherThanInherited(t *testing.T) {
	c := patientContract()
	if got := c.Flow(); got != FlowDirectIngest {
		t.Fatalf("a contract with no run.flow inferred %q, want %q", got, FlowDirectIngest)
	}
	// And it is still available to anybody who wants it.
	c.Run.Flow = FlowExtractIngest
	if got := c.Flow(); got != FlowExtractIngest {
		t.Fatalf("an explicit extract-ingest became %q", got)
	}
}

// A transfer means the bytes go somewhere else before they are committed, which
// is the opposite of writing them at the destination.
func TestATransferKeepsTheStagedShape(t *testing.T) {
	c := patientContract()
	c.Transfer = &Transfer{Provider: "aws", Bucket: "landing", DestPath: "p", AuthRef: "env:T"}
	if got := c.Flow(); got != FlowExtractTransferIngest {
		t.Fatalf("a contract with a transfer inferred %q, want %q", got, FlowExtractTransferIngest)
	}
}

// The legacy alias is left alone on purpose: it has always meant extract-ingest,
// and renaming it would quietly change what existing contracts do.
func TestTheLegacyDirectAliasStillMeansExtractIngest(t *testing.T) {
	c := patientContract()
	c.Run.Flow = "direct"
	if got := c.Flow(); got != FlowExtractIngest {
		t.Fatalf("legacy alias %q now means %q", "direct", got)
	}
}

// scd2 is refused while the contract is being written, not after the extract
// has read the whole source.
//
// It used to validate, run for as long as the source took, and stop at the
// ingest step on "designed but not yet built" — a refusal that no input could
// have avoided, reached only after paying for the run.
func TestScd2IsRefusedAtAuthorTime(t *testing.T) {
	c := patientContract()
	c.Destination.Load = LoadSpec{Mode: "scd2", Keys: []string{"PATIENT_ID"},
		SCD2: &SCD2{EffectiveFrom: "UPDATED_TS"}}
	err := c.Validate()
	if err == nil {
		t.Fatal("an scd2 contract validated, and could never have run")
	}
	for _, want := range []string{"scd2", "not implemented", "upsert"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("refusal does not mention %q: %v", want, err)
		}
	}
}

// The fields still parse, so an existing scd2 contract loads and is told why it
// cannot run rather than failing to load at all.
func TestAnScd2ContractStillParses(t *testing.T) {
	c := patientContract()
	c.Destination.Load = LoadSpec{Mode: "scd2", Keys: []string{"PATIENT_ID"},
		SCD2: &SCD2{EffectiveFrom: "UPDATED_TS", TrackColumns: []string{"PLAN_CODE"}}}
	if c.Destination.Load.SCD2.EffectiveFrom != "UPDATED_TS" {
		t.Fatal("scd2 fields no longer parse, so an old contract cannot even be read")
	}
}
