package contract

import "strings"
import "testing"

// A contract that names a column the schema does not define used to pass
// authoring and die in the engine, mid-run: a typo'd key failed at ingest
// with "key column not in batch", after extract and transfer had already run.
// Every check here is a failure moved to where someone is still looking.

func TestTypoLoadKeyRefused(t *testing.T) {
	c := patientContract()
	c.Destination.Load.Keys = []string{"PATIENT_ID", "MEMBER_IDD"}
	err := c.Validate()
	if err == nil {
		t.Fatal("load key not in schema.fields was accepted")
	}
	if !strings.Contains(err.Error(), `MEMBER_IDD`) || !strings.Contains(err.Error(), "load.keys") {
		t.Errorf("error should name the column and where it was named: %v", err)
	}
}

func TestKeyMayUseTargetAlias(t *testing.T) {
	c := patientContract()
	for i := range c.Schema.Fields {
		if c.Schema.Fields[i].Name == "PATIENT_ID" {
			c.Schema.Fields[i].Target = "PATIENT_NR"
		}
	}
	c.Destination.Load.Keys = []string{"PATIENT_NR"}
	if err := c.Validate(); err != nil {
		t.Fatalf("key named by its target alias rejected: %v", err)
	}
}

func TestTypoWatermarkRefused(t *testing.T) {
	c := patientContract()
	c.Extract.WatermarkColumn = "UPDATED_TSX"
	if err := c.Validate(); err == nil {
		t.Fatal("watermark column not in schema.fields was accepted")
	}
}

func TestTypoTokenizationColumnRefused(t *testing.T) {
	c := patientContract()
	c.Tokenization = &Tokenization{Vault: "vault-prod", FailPolicy: "closed",
		Columns: []TokenColumn{{Name: "FIRST_NME", Class: ClassPII, Mode: ModeFPE}}}
	if err := c.Validate(); err == nil {
		t.Fatal("tokenization column not in schema.fields was accepted")
	}
}

func TestScd2TrackColumnTypoRefused(t *testing.T) {
	c := patientContract()
	c.Destination.Load.SCD2.TrackColumns = []string{"PLAN_CODED"}
	if err := c.Validate(); err == nil {
		t.Fatal("scd2 track column not in schema.fields was accepted")
	}
}

func TestScd2EngineWrittenColumnsNeedNotBeSourced(t *testing.T) {
	// EFFECTIVE_TO is defaulted by applyDefaults precisely because nobody
	// sources it: the loader writes it. Its absence from schema.fields is the
	// ordinary case, not an error.
	c := patientContract()
	if c.Destination.Load.SCD2.EffectiveToColumn != "EFFECTIVE_TO" {
		t.Fatalf("fixture expected default effective_to, got %q", c.Destination.Load.SCD2.EffectiveToColumn)
	}
	if err := c.Validate(); err != nil {
		t.Fatalf("defaulted scd2 columns treated as missing: %v", err)
	}
}

func TestAddedColumnSatisfiesReference(t *testing.T) {
	c := patientContract()
	c.Schema.Added = []AddedColumn{{Name: "BATCH_DT", Type: "date", Value: "${run.date}"}}
	c.Extract.PartitionColumn = "BATCH_DT"
	if err := c.Validate(); err != nil {
		t.Fatalf("reference to an added column rejected: %v", err)
	}
}

func TestParallelWithoutPartitionColumnRefused(t *testing.T) {
	c := patientContract()
	c.Extract = Extract{Parallel: 4}
	if err := c.Validate(); err == nil {
		t.Fatal("parallel > 1 without partition_column was accepted")
	}
	c.Extract.PartitionColumn = "PATIENT_ID"
	if err := c.Validate(); err != nil {
		t.Fatalf("parallel with partition_column rejected: %v", err)
	}
}

func TestLuhnScanRefusedWithoutCapability(t *testing.T) {
	c := patientContract()
	c.Tokenization = &Tokenization{Vault: "vault-prod", FailPolicy: "closed",
		Columns: []TokenColumn{{Name: "MEMBER_ID", Class: ClassPII, Mode: ModeFPE}},
		DLP:     &DLP{LuhnScan: "fail"}}
	if err := c.Validate(); err == nil {
		t.Fatal("luhn_scan accepted against an engine that cannot perform it")
	}
	if err := c.ValidateWith(Capabilities{LuhnScan: true}); err != nil {
		t.Fatalf("luhn_scan rejected even when declared capable: %v", err)
	}
}
