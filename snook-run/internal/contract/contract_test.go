package contract

import (
	"os"
	"path/filepath"
	"testing"
)

// Same healthcare fixture + golden as snook-extract's manifest_test.go and the
// Python flow suite — the tri-implementation parity pin.
const patientGolden = "sha256:0dd4aa35e0f2100a9939ea982fcec21d554d25aa18c6c838b3cd665b50ce55ec"

func patientContract() *Contract {
	c := &Contract{
		Version: 1, Name: "patient",
		Source: Source{Kind: "sql", Engine: "db2", DSNRef: "env:PATIENT_DSN", Table: "HC.PATIENT"},
		Schema: Schema{Fields: []Field{
			{Name: "PATIENT_ID", Type: "integer", Nullable: false},
			{Name: "MEMBER_ID", Type: "varchar(20)", Nullable: false},
			{Name: "FIRST_NAME", Type: "varchar(50)", Nullable: true},
			{Name: "LAST_NAME", Type: "varchar(50)", Nullable: true},
			{Name: "DOB", Type: "date", Nullable: true},
			{Name: "GENDER", Type: "char(1)", Nullable: true},
			{Name: "PLAN_CODE", Type: "varchar(10)", Nullable: true},
			{Name: "UPDATED_TS", Type: "timestamp", Nullable: true},
		}},
		Destination: Destination{
			Catalog:      Catalog{Type: "rest", URI: "https://cat", PropsRef: "env:P"},
			Table:        "raw.patient",
			LandedPrefix: "s3://landing/patient",
			Load:         LoadSpec{Mode: "upsert", Keys: []string{"PATIENT_ID"}},
		},
	}
	c.applyDefaults()
	return c
}

func TestFingerprintGoldenParity(t *testing.T) {
	if got := patientContract().Fingerprint(); got != patientGolden {
		t.Fatalf("snook-run/snook-extract fingerprint parity broken:\n got %s\nwant %s", got, patientGolden)
	}
}

func TestValidContract(t *testing.T) {
	if err := patientContract().Validate(); err != nil {
		t.Fatalf("valid contract rejected: %v", err)
	}
}

func TestDestinationFormatCatalogMatrix(t *testing.T) {
	for _, provider := range []string{"rest", "polaris", "unity", "glue", "sql", "hive"} {
		c := patientContract()
		c.Destination.Catalog.Provider = provider
		c.Destination.Catalog.Type = provider
		if provider == "unity" {
			// Unity addresses a column as catalog.schema.table.column, so its
			// table is three-part. See TestAUnityDestinationNeedsAThreePartTable.
			c.Destination.Table = "main.raw.patient"
		}
		if err := c.Validate(); err != nil {
			t.Fatalf("iceberg provider %s rejected: %v", provider, err)
		}
	}

	// Delta is refused by default: the writer exists behind a build tag, but
	// delta-go is not mature enough to stand behind, and a contract that
	// names it must not validate clean against a toolchain that cannot
	// honour it. A toolchain that ships delta declares so through
	// Capabilities.
	c := patientContract()
	c.Destination.Format = "delta"
	c.Destination.Catalog.Provider = "path"
	c.Destination.Catalog.Type = "path"
	if err := c.Validate(); err == nil {
		t.Fatal("delta accepted against default capabilities")
	}
	if err := c.ValidateWith(Capabilities{Delta: true}); err == nil {
		t.Fatal("delta with path catalog rejected even when declared capable")
	}
}

func TestInvalidContracts(t *testing.T) {
	c := patientContract()
	c.Destination.Load.Keys = nil
	if c.Validate() == nil {
		t.Fatal("upsert without keys accepted")
	}
	c = patientContract()
	c.Source.DSNRef = "plaintext"
	if c.Validate() == nil {
		t.Fatal("bad ref scheme accepted")
	}
	c = patientContract()
	c.DQ.Rules = []Rule{{Check: "sql_expr", OnFail: "fail"}}
	if c.Validate() == nil {
		t.Fatal("unknown dq check accepted")
	}
	c = patientContract()
	c.Source.Query = "SELECT 1" // table AND query
	if c.Validate() == nil {
		t.Fatal("table+query both set accepted")
	}
	c = patientContract()
	c.Run.Flow = FlowExtractTransferIngest
	if c.Validate() == nil {
		t.Fatal("transfer flow without transfer configuration accepted")
	}
	c = patientContract()
	c.Transfer = &Transfer{Provider: "aws", Bucket: "landing", DestPath: "patient", AuthRef: "plaintext"}
	if c.Validate() == nil {
		t.Fatal("plaintext transfer auth reference accepted")
	}
	c = patientContract()
	c.Destination.Format = "delta"
	c.Destination.Load.Mode = "upsert"
	if c.Validate() == nil {
		t.Fatal("delta upsert accepted")
	}
	c = patientContract()
	c.Destination.Catalog.Provider = "polaris"
	if c.Validate() == nil {
		t.Fatal("conflicting catalog type and provider accepted")
	}
	c = patientContract()
	c.Source.Lineage.Namespace = "db2://prod"
	if c.Validate() == nil {
		t.Fatal("partial source lineage identity accepted")
	}
	c = patientContract()
	c.Destination.Lineage.Name = "raw.patient"
	if c.Validate() == nil {
		t.Fatal("partial destination lineage identity accepted")
	}
}

func TestFlowMatrix(t *testing.T) {
	// Nothing declared: the extract writes straight to the destination.
	c := patientContract()
	if c.Flow() != FlowDirectIngest {
		t.Fatalf("want %s, got %s", FlowDirectIngest, c.Flow())
	}
	c.Transfer = &Transfer{Provider: "azure"}
	if c.Flow() != FlowExtractTransferIngest {
		t.Fatalf("want ETI, got %s", c.Flow())
	}
	c.Source = Source{Kind: "files", Path: "/land/p.parquet"}
	if c.Flow() != FlowTransferIngest {
		t.Fatalf("want TI, got %s", c.Flow())
	}
	c.Transfer = nil
	if c.Flow() != FlowIngestOnly {
		t.Fatalf("want %s, got %s", FlowIngestOnly, c.Flow())
	}
	c.Run.Flow = "direct"
	if c.Flow() != FlowExtractIngest {
		t.Fatalf("legacy direct alias was not normalized: %s", c.Flow())
	}
	c.Run.Flow = "ingest"
	if c.Flow() != FlowIngestOnly {
		t.Fatalf("legacy ingest alias was not normalized: %s", c.Flow())
	}
}

func TestLoadFromYAML(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "claim.yaml")
	yaml := `contract: 1
name: claim
source:
  kind: sql
  engine: db2
  dsn_ref: env:CLAIM_DSN
  table: HC.CLAIM
schema:
  fields:
    - {name: CLAIM_ID, type: bigint, nullable: false}
    - {name: CLAIM_AMOUNT, type: "decimal(11,2)", nullable: true}
destination:
  catalog: {uri: https://cat}
  table: raw.claim
  landed_prefix: s3://landing/claim
  load:
    mode: upsert
    keys: [CLAIM_ID]
`
	if err := os.WriteFile(p, []byte(yaml), 0o644); err != nil {
		t.Fatal(err)
	}
	c, err := Load(p)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	if c.Policy.SchemaCheck != "fingerprint" || c.Destination.Format != "iceberg" ||
		c.Destination.Catalog.Provider != "rest" || c.Destination.Catalog.Type != "rest" {
		t.Fatal("defaults not applied")
	}
	// A contract that says nothing about flows writes straight to the
	// destination. Staging is what somebody asks for, not what they get.
	if c.Flow() != FlowDirectIngest {
		t.Fatalf("flow inferred as %q, want %q", c.Flow(), FlowDirectIngest)
	}
}
