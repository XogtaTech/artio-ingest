package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func budgetDoc(extract string) string {
	return `
contract: 1
name: customer
source:
  kind: unload
  copybook: /tmp/cust.cpy
  data: /tmp/cust.dat
  code_page: cp037
extract:
` + extract + `
schema:
  fields:
    - name: CUSTOMER_ID
      type: integer
      nullable: false
destination:
  format: iceberg
  catalog:
    provider: rest
    type: rest
    uri: https://catalog.example
  table: raw.customer
  landed_prefix: s3://landing/customer
  load:
    mode: append
policy:
  schema_check: fingerprint
  on_drift: fail
run:
  flow: direct-ingest
`
}

func loadBudgetDoc(t *testing.T, extract string) (*Contract, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "contract.yaml")
	if err := os.WriteFile(path, []byte(budgetDoc(extract)), 0o600); err != nil {
		t.Fatal(err)
	}
	return Load(path)
}

// The three settings measured this week have to survive the YAML, not merely
// exist as struct fields. A misspelled tag is the quietest failure here: the
// document validates, every test that sets the field directly still passes, and
// the budget the author wrote is dropped somewhere between the contract and the
// run — which is exactly the class of bug that made a run take 17 minutes
// instead of 4 and told nobody.
func TestDecodeBudgetsParseFromTheContract(t *testing.T) {
	c, err := loadBudgetDoc(t, "  decode_workers: 8\n  batch_rows: 32768\n  vault_window: 25000\n")
	if err != nil {
		t.Fatal(err)
	}
	if c.Extract.DecodeWorkers != 8 {
		t.Errorf("extract.decode_workers parsed as %d, want 8", c.Extract.DecodeWorkers)
	}
	if c.Extract.BatchRows != 32768 {
		t.Errorf("extract.batch_rows parsed as %d, want 32768", c.Extract.BatchRows)
	}
	if c.Extract.VaultWindow != 25000 {
		t.Errorf("extract.vault_window parsed as %d, want 25000", c.Extract.VaultWindow)
	}
}

// Omitted means the engine's default, which is what every contract written
// before these fields existed means. They must not become required.
func TestDecodeBudgetsAreOptional(t *testing.T) {
	c, err := loadBudgetDoc(t, "  shard_bytes: 134217728\n")
	if err != nil {
		t.Fatal(err)
	}
	if c.Extract.DecodeWorkers != 0 || c.Extract.BatchRows != 0 || c.Extract.VaultWindow != 0 {
		t.Fatalf("absent budgets did not default to zero: %+v", c.Extract)
	}
}

// A refusal has to say which setting and what the range is. An operator reading
// this has typed a number into a form; "invalid extract" sends them to the
// wrong place.
func TestABudgetOutOfRangeSaysWhichAndWhy(t *testing.T) {
	for _, tc := range []struct{ name, extract, want string }{
		{"negative workers", "  decode_workers: -1\n", "decode_workers"},
		{"absurd workers", "  decode_workers: 500\n", "decode_workers"},
		{"batch below the floor", "  batch_rows: 12\n", "batch_rows"},
		{"batch above the ceiling", "  batch_rows: 5000000\n", "batch_rows"},
		{"window below the floor", "  vault_window: 12\n", "vault_window"},
		{"window above the ceiling", "  vault_window: 5000000\n", "vault_window"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := loadBudgetDoc(t, tc.extract)
			if err == nil {
				t.Fatal("an out-of-range budget was accepted")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error %q does not name %s", err, tc.want)
			}
		})
	}
}
