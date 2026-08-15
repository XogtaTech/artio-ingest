package contract

import (
	"strings"
	"testing"
)

// direct-ingest is the flow. The platform runs where the data is, writes
// Parquet at the destination prefix and commits it by reference — no cluster,
// nothing deployed beside the warehouse. What differs between sources is how
// the bytes are produced, not what happens to them, so every source kind has
// to be accepted here.
//
// It used to require a source "something extracts from", which left every file
// source with no append path at all: append wants files landed at the prefix,
// extract-ingest never puts them there, and the only flow that did needed a
// separate transfer tool and an object store.

func directFileContract(format, mode string) *Contract {
	c := patientContract()
	c.Run.Flow = FlowDirectIngest
	c.Source = Source{Kind: "files", Path: "/data/claims." + format, Format: format}
	c.Destination.LandedPrefix = "s3://bucket/landed"
	c.Destination.Load = LoadSpec{Mode: mode, Keys: []string{"PATIENT_ID"}}
	return c
}

func TestDirectIngestAcceptsEverySourceKind(t *testing.T) {
	for _, format := range []string{"csv", "jsonl", "avro", "parquet"} {
		if err := directFileContract(format, "append").Validate(); err != nil {
			t.Errorf("direct-ingest rejected a %s file source: %v", format, err)
		}
	}

	sql := patientContract()
	sql.Run.Flow = FlowDirectIngest
	sql.Destination.LandedPrefix = "s3://bucket/landed"
	sql.Destination.Load = LoadSpec{Mode: "append"}
	if err := sql.Validate(); err != nil {
		t.Errorf("direct-ingest rejected a sql source: %v", err)
	}
}

func TestDirectIngestSupportsUpsert(t *testing.T) {
	if err := directFileContract("csv", "upsert").Validate(); err != nil {
		t.Errorf("direct-ingest rejected upsert: %v", err)
	}
	sql := patientContract()
	sql.Run.Flow = FlowDirectIngest
	sql.Destination.LandedPrefix = "s3://bucket/landed"
	sql.Destination.Load = LoadSpec{Mode: "upsert", Keys: []string{"PATIENT_ID"}}
	if err := sql.Validate(); err != nil {
		t.Errorf("direct-ingest rejected upsert on sql: %v", err)
	}
}

func TestDirectIngestStillNeedsSomewhereToLand(t *testing.T) {
	c := directFileContract("csv", "append")
	c.Destination.LandedPrefix = ""
	err := c.Validate()
	if err == nil {
		t.Fatal("direct-ingest with no landed_prefix was accepted")
	}
	if !strings.Contains(err.Error(), "landed_prefix") {
		t.Errorf("error does not name the missing field: %v", err)
	}
}

func TestDirectIngestRejectsScd2AsUnbuilt(t *testing.T) {
	c := directFileContract("csv", "scd2")
	c.Destination.Load.SCD2 = &SCD2{EffectiveFrom: "FILED_TS"}
	err := c.Validate()
	if err == nil {
		t.Fatal("scd2 was accepted, but snook-load has no scd2 mode")
	}
	if !strings.Contains(err.Error(), "scd2") {
		t.Errorf("error does not name the mode: %v", err)
	}
}

// A Parquet source has nothing to convert, but the staged extract flows still
// have nothing to do with it — that advice should point at direct-ingest now.
func TestParquetOnAStagedExtractFlowPointsAtDirectIngest(t *testing.T) {
	c := directFileContract("parquet", "append")
	c.Run.Flow = FlowExtractIngest
	c.Destination.Load = LoadSpec{Mode: "upsert", Keys: []string{"PATIENT_ID"}}
	err := c.Validate()
	if err == nil {
		t.Fatal("extract-ingest on a Parquet source was accepted")
	}
	if !strings.Contains(err.Error(), "direct-ingest") {
		t.Errorf("error should name the flow that does work: %v", err)
	}
}
