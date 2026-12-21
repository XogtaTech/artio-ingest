package runner

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// The egress refusal has to land before anything is read or written: no run
// directory, no extract, no mirror. These run the real Run with fake tools
// and a source holding a recognisable value, and check both that the refusal
// happens first and that the value never reaches it.

const clearValue = "4111111111111111"

func egressRun(t *testing.T, egress contract.EgressPolicy) (stateDir string, err error) {
	t.Helper()
	t.Setenv(contract.EgressEnv, "")
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	inputPath := filepath.Join(tempDir, "input.csv")
	if err := os.WriteFile(inputPath, []byte("CUSTOMER_ID\n"+clearValue+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	c := testContract(contract.FlowDirectIngest, inputPath)
	c.Destination.Egress = egress
	c.Tokenization = &contract.Tokenization{
		Vault: "vault-prod", FailPolicy: "closed",
		Columns: []contract.TokenColumn{{
			Name: "CUSTOMER_ID", Class: contract.ClassPCI, Mode: contract.ModeNone,
			Descoping: "none", UnprotectedReason: "legacy feed",
			AcknowledgedBy: "data-owner", AcknowledgedAt: "2026-08-12T09:00:00Z",
		}},
	}
	contractPath := filepath.Join(tempDir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte("contract: 1\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	stateDir = filepath.Join(tempDir, "state")
	return stateDir, Run(c, contractPath, Options{StateDir: stateDir, BinDir: binDir})
}

func TestProtectedDestinationRefusesBeforeAnythingIsWritten(t *testing.T) {
	// An s3:// landing prefix with nothing stated: protected by default.
	stateDir, err := egressRun(t, "")
	if err == nil {
		t.Fatal("a protected destination ran a column carried in the clear")
	}
	msg := err.Error()
	for _, want := range []string{`"CUSTOMER_ID"`, "egress policy protected"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal does not name %s: %v", want, msg)
		}
	}
	if strings.Contains(msg, clearValue) {
		t.Fatalf("refusal carries the column's value: %v", msg)
	}
	if _, statErr := os.Stat(stateDir); !os.IsNotExist(statErr) {
		t.Fatalf("the run got as far as creating state (%v); the refusal must come first", statErr)
	}
}

func TestPermittedDestinationIsNotRefusedForEgress(t *testing.T) {
	stateDir, err := egressRun(t, contract.EgressPermitted)
	if err != nil && strings.Contains(err.Error(), "egress policy") {
		t.Fatalf("a permitted destination was refused for egress: %v", err)
	}
	if _, statErr := os.Stat(stateDir); statErr != nil {
		t.Fatalf("a permitted run never started: %v", statErr)
	}
}

// namedEgressRun loads a contract naming bank-lake from a catalogs file, as a
// deployment does, and runs it with fake tools over a clear PCI column.
func namedEgressRun(t *testing.T, catalogs string) (stateDir string, err error) {
	t.Helper()
	return namedEgressRunWith(t, catalogs, nil)
}

// namedEgressRunWith is namedEgressRun with the run's options adjusted by
// with, when it is not nil.
func namedEgressRunWith(t *testing.T, catalogs string, with func(*Options)) (stateDir string, err error) {
	t.Helper()
	t.Setenv(contract.EgressEnv, "")
	contract.SetEgress("")
	t.Cleanup(func() { contract.SetEgress("") })
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	inputPath := filepath.Join(tempDir, "input.csv")
	if err := os.WriteFile(inputPath, []byte("CUSTOMER_ID\n"+clearValue+"\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	cf := filepath.Join(tempDir, "catalogs.json")
	if err := os.WriteFile(cf, []byte(strings.ReplaceAll(catalogs, "TMP", tempDir)), 0o600); err != nil {
		t.Fatal(err)
	}
	contract.SetCatalogsFile(cf)
	t.Cleanup(func() { contract.SetCatalogsFile("") })
	doc := `contract: 1
name: customer
source:
  kind: files
  path: ` + inputPath + `
schema:
  fields:
    - name: CUSTOMER_ID
      type: integer
      nullable: false
destination:
  format: iceberg
  catalog: bank-lake
  table: raw.customer
  load:
    mode: append
policy:
  schema_check: fingerprint
  on_drift: fail
run:
  flow: direct-ingest
tokenization:
  vault: vault-prod
  fail_policy: closed
  columns:
    - name: CUSTOMER_ID
      class: pci
      mode: none
      descoping: none
      unprotected_reason: legacy feed
      acknowledged_by: data-owner
      acknowledged_at: "2026-08-12T09:00:00Z"
`
	contractPath := filepath.Join(tempDir, "contract.yaml")
	if err := os.WriteFile(contractPath, []byte(doc), 0o640); err != nil {
		t.Fatal(err)
	}
	c, err := contract.Load(contractPath)
	if err != nil {
		t.Fatalf("the contract itself must stay valid: %v", err)
	}
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	stateDir = filepath.Join(tempDir, "state")
	opts := Options{StateDir: stateDir, BinDir: binDir}
	if with != nil {
		with(&opts)
	}
	return stateDir, Run(c, contractPath, opts)
}

// The local demo's lake says permitted for itself; a cloud mirror and a cloud
// catalog committed beside it say nothing. The run is refused before a row is
// read, and the refusal names the cloud destination, not the lake.
func TestAnOnSiteExceptionDoesNotCarryAClearColumnToTheCloud(t *testing.T) {
	stateDir, err := namedEgressRun(t, `{
  "bank-lake": {"kind": "rest", "warehouse": "s3://warehouse/", "egress": "permitted",
                "also": ["cloud-mirror", "cloud-unity"],
                "properties": {"uri": "http://localhost:8182"}},
  "cloud-mirror": {"kind": "biglake", "warehouse": "gs://cloud-lake/"},
  "cloud-unity": {"kind": "unity", "warehouse": "main", "landing": "@table",
                  "properties": {"uri": "https://unity.example/api"}}
}`)
	if err == nil {
		t.Fatal("a clear column ran to a cloud mirror under an on-site lake's exception")
	}
	msg := err.Error()
	for _, want := range []string{`"CUSTOMER_ID"`, "egress policy protected", "cloud-mirror"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal does not say %s: %v", want, msg)
		}
	}
	if strings.Contains(msg, clearValue) {
		t.Fatalf("refusal carries the column's value: %v", msg)
	}
	if _, statErr := os.Stat(stateDir); !os.IsNotExist(statErr) {
		t.Fatalf("the run got as far as creating state (%v); the refusal must come first", statErr)
	}
}

// Every destination on this machine: the run starts, and its manifest records
// each destination's policy and who stated it.
func TestALocalOnlyNamedRunStillRunsAndRecordsEachDestination(t *testing.T) {
	stateDir, err := namedEgressRun(t, `{
  "bank-lake": {"kind": "rest", "warehouse": "file://TMP/lake", "also": ["second"],
                "properties": {"uri": "http://localhost:8182"}},
  "second": {"kind": "rest", "warehouse": "file://TMP/second",
             "properties": {"uri": "http://localhost:8183"}}
}`)
	if err != nil && strings.Contains(err.Error(), "egress policy") {
		t.Fatalf("a local-only run was refused for egress: %v", err)
	}
	// The fake tools may fail the run later; egress admitted it, and the
	// manifest is written either way.
	runs, _ := filepath.Glob(filepath.Join(stateDir, "customer", "runs", "*", "run.json"))
	if len(runs) == 0 {
		t.Fatalf("a permitted run left no run.json under %s (err %v)", stateDir, err)
	}
	b, rerr := os.ReadFile(runs[0])
	if rerr != nil {
		t.Fatal(rerr)
	}
	var rm struct {
		Egress *contract.EgressDecision `json:"egress"`
	}
	if jerr := json.Unmarshal(b, &rm); jerr != nil {
		t.Fatal(jerr)
	}
	if rm.Egress == nil || rm.Egress.Policy != contract.EgressPermitted || len(rm.Egress.Destinations) != 2 {
		t.Fatalf("run.json egress does not record both destinations: %s", b)
	}
	for _, d := range rm.Egress.Destinations {
		if d.Policy != contract.EgressPermitted || d.Source == "" || d.Location == "" {
			t.Errorf("destination recorded without its policy, source or location: %+v", d)
		}
	}
}

// A catalog whose own entry turns its certificate check off is the
// customer's choice: the run goes ahead and run.json names the catalog.
func TestAnUnverifiedCatalogIsRecordedInTheRun(t *testing.T) {
	stateDir, err := namedEgressRun(t, `{
  "bank-lake": {"kind": "rest", "warehouse": "file://TMP/lake", "also": ["second"],
                "properties": {"uri": "https://catalog.internal:8181", "rest.tls.skip-verify": "true"}},
  "second": {"kind": "rest", "warehouse": "file://TMP/second",
             "properties": {"uri": "https://catalog.internal:8183"}}
}`)
	runs, _ := filepath.Glob(filepath.Join(stateDir, "customer", "runs", "*", "run.json"))
	if len(runs) == 0 {
		t.Fatalf("no run.json under %s (err %v)", stateDir, err)
	}
	b, rerr := os.ReadFile(runs[0])
	if rerr != nil {
		t.Fatal(rerr)
	}
	var rm struct {
		CatalogTLS []contract.CatalogTLS `json:"catalog_tls"`
	}
	if jerr := json.Unmarshal(b, &rm); jerr != nil {
		t.Fatal(jerr)
	}
	if len(rm.CatalogTLS) != 1 || rm.CatalogTLS[0].Catalog != "bank-lake" || rm.CatalogTLS[0].Verify ||
		rm.CatalogTLS[0].Setting != "rest.tls.skip-verify=true" {
		t.Fatalf("run.json catalog_tls = %+v", rm.CatalogTLS)
	}
}
