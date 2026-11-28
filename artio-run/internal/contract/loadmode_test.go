package contract

import (
	"strings"
	"testing"
)

// The pair the authoring UI offers by default. Nothing had ever run it: every
// contract in the 234-pipeline matrix used upsert, so the default path and the
// tested path were different paths.

func modeContract(flow, mode, landed string) *Contract {
	c := patientContract()
	c.Run.Flow = flow
	c.Destination.Load = LoadSpec{Mode: mode, Keys: []string{"PATIENT_ID"}}
	c.Destination.LandedPrefix = landed
	return c
}

func TestAppendNeedsSomewhereToLand(t *testing.T) {
	err := modeContract(FlowExtractTransferIngest, "append", "").Validate()
	if err == nil {
		t.Fatal("append with no landed_prefix was accepted")
	}
	if !strings.Contains(err.Error(), "landed_prefix") {
		t.Errorf("error does not name the missing field: %v", err)
	}
}

func TestAppendRejectedOnExtractIngest(t *testing.T) {
	// Proven by running it: extract writes to the run directory, the loader
	// looks at landed_prefix, finds nothing, and the run dies having already
	// read the whole source.
	err := modeContract(FlowExtractIngest, "append", "s3://bucket/landed").Validate()
	if err == nil {
		t.Fatal("append + extract-ingest was accepted")
	}
	for _, want := range []string{"extract-ingest", "upsert"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error does not mention %q, so it does not say what to do: %v", want, err)
		}
	}
}

func TestAppendAcceptedOnAFlowThatLandsFiles(t *testing.T) {
	// transfer-ingest also lands files, but it requires a files source, and this
	// fixture is a SQL one — covered by its own flow rules rather than here.
	for _, flow := range []string{FlowExtractTransferIngest} {
		c := modeContract(flow, "append", "s3://bucket/landed")
		// These flows move the files, which is what puts them where append
		// expects to find them, so they carry transfer configuration too.
		c.Transfer = &Transfer{Provider: "s3", Bucket: "bucket", DestPath: "landed"}
		if err := c.Validate(); err != nil {
			t.Errorf("append rejected on %s: %v", flow, err)
		}
	}
}

func TestUpsertOnExtractIngestIsFine(t *testing.T) {
	// The combination that actually ran: 2000 rows from a CSV authored in the
	// UI, merged into raw.uitest_run.
	if err := modeContract(FlowExtractIngest, "upsert", "").Validate(); err != nil {
		t.Fatalf("upsert + extract-ingest rejected: %v", err)
	}
}
