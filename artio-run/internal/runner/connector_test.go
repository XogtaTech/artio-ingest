package runner

import (
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

func TestAConnectorSourceRunsThroughConnect(t *testing.T) {
	t.Setenv("HANA_PASSWORD", "s3cr3t")
	c := testContract(contract.FlowDirectIngest, "/land/input.parquet")
	c.Transfer = nil
	c.Source = contract.Source{Kind: "hana", DSNRef: "env:HANA_PASSWORD", Table: "EMR.PATIENT",
		Options: map[string]string{"host": "hana:39041", "user": "ARTIO"}}
	argv, env, err := extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if argv[0] != "connect" || flagValue(argv, "-kind") != "hana" || flagValue(argv, "-location") != "EMR.PATIENT" {
		t.Fatalf("argv: %v", argv)
	}
	if got := flagValue(argv, "-options"); got != `{"host":"hana:39041","user":"ARTIO"}` {
		t.Fatalf("-options: %s", got)
	}
	if strings.Contains(strings.Join(argv, " "), "s3cr3t") {
		t.Fatal("the credential reached argv")
	}
	if !contains(env, "PARQ_DSN=s3cr3t") {
		t.Fatalf("the credential did not reach the environment: %v", env)
	}
	if ref := sourceLineageRef(c); !strings.HasPrefix(ref.Namespace, "urn:xogta:source:hana:") || ref.Name != "EMR.PATIENT" {
		t.Fatalf("lineage: %+v", ref)
	}
}

// A snapshot from a connector is stamped with its business day as one from a
// table is: schema.added reaches artio-extract connect as -add, resolved.
func TestAConnectorSnapshotCarriesItsAddedColumns(t *testing.T) {
	t.Setenv("HANA_PASSWORD", "s3cr3t")
	c := testContract(contract.FlowDirectIngest, "/land/input.parquet")
	c.Transfer = nil
	c.Source = contract.Source{Kind: "hana", DSNRef: "env:HANA_PASSWORD", Table: "EMR.PATIENT",
		Options: map[string]string{"host": "hana:39041", "user": "ARTIO"}}
	c.Schema.Added = []contract.AddedColumn{{Name: "business_date", Type: "date", Value: "${run.business_date}"}}
	if err := c.Validate(); err != nil {
		t.Fatalf("a connector snapshot: %v", err)
	}
	argv, _, err := extractArgv(c, "/run/extract.manifest.json", "/run",
		Options{RunValues: contract.RunValues{BusinessDate: "2026-12-06"}})
	if err != nil {
		t.Fatal(err)
	}
	if argv[0] != "connect" || flagValue(argv, "-add") != "business_date:date=2026-12-06" {
		t.Fatalf("argv: %v", argv)
	}
}

func contains(xs []string, x string) bool {
	for _, v := range xs {
		if v == x {
			return true
		}
	}
	return false
}

// source.contract v2 reaches artio-extract connect as -contract v2, with the
// watermark column and an incremental run's lower bound as the sql path
// passes them; v1, the default, leaves argv as it was.
func TestAConnectorSourceUnderContractV2(t *testing.T) {
	t.Setenv("HANA_PASSWORD", "s3cr3t")
	c := testContract(contract.FlowDirectIngest, "/land/input.parquet")
	c.Transfer = nil
	c.Source = contract.Source{Kind: "hana", DSNRef: "env:HANA_PASSWORD", Table: "EMR.PATIENT"}
	argv, _, err := extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if flagValue(argv, "-contract") != "" {
		t.Fatalf("a v1 source's argv names a contract: %v", argv)
	}
	c.Source.Contract = "v2"
	c.Extract.WatermarkColumn = c.Schema.Fields[0].Name
	if err := c.Validate(); err != nil {
		t.Fatal(err)
	}
	argv, _, err = extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if flagValue(argv, "-contract") != "v2" || flagValue(argv, "-watermark-column") != c.Schema.Fields[0].Name {
		t.Fatalf("argv: %v", argv)
	}
}
