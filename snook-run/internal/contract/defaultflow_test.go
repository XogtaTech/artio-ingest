package contract

import (
	"strings"
	"testing"
)

// A contract that says nothing about flows writes straight to the destination.
func TestStagingIsAskedForRatherThanInherited(t *testing.T) {
	c := patientContract()
	if got := c.Flow(); got != FlowDirectIngest {
		t.Fatalf("a contract with no run.flow inferred %q, want %q", got, FlowDirectIngest)
	}
	c.Run.Flow = FlowExtractIngest
	if got := c.Flow(); got != FlowExtractIngest {
		t.Fatalf("an explicit extract-ingest became %q", got)
	}
}

// A transfer moves the bytes elsewhere first, so it keeps the staged shape.
func TestATransferKeepsTheStagedShape(t *testing.T) {
	c := patientContract()
	c.Transfer = &Transfer{Provider: "aws", Bucket: "landing", DestPath: "p", AuthRef: "env:T"}
	if got := c.Flow(); got != FlowExtractTransferIngest {
		t.Fatalf("a contract with a transfer inferred %q, want %q", got, FlowExtractTransferIngest)
	}
}

// Left alone on purpose: renaming it would change what existing contracts do.
func TestTheLegacyDirectAliasStillMeansExtractIngest(t *testing.T) {
	c := patientContract()
	c.Run.Flow = "direct"
	if got := c.Flow(); got != FlowExtractIngest {
		t.Fatalf("legacy alias %q now means %q", "direct", got)
	}
}

// scd2 used to validate, run the whole extract, then stop at the ingest step on
// a refusal no input could have avoided.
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

// The fields still parse, so an old contract loads and is told why.
func TestAnScd2ContractStillParses(t *testing.T) {
	c := patientContract()
	c.Destination.Load = LoadSpec{Mode: "scd2", Keys: []string{"PATIENT_ID"},
		SCD2: &SCD2{EffectiveFrom: "UPDATED_TS", TrackColumns: []string{"PLAN_CODE"}}}
	if c.Destination.Load.SCD2.EffectiveFrom != "UPDATED_TS" {
		t.Fatal("scd2 fields no longer parse, so an old contract cannot be read")
	}
}
