package contract

import (
	"os"
	"path/filepath"
	"testing"
)

// The two budgets have to survive the YAML, not just exist as struct fields.
//
// A misspelled tag is the quietest failure in this file: the document is valid,
// every test that sets the field directly still passes, and the setting the
// author wrote is dropped between the contract and the run.
func TestBudgetsParseFromTheContract(t *testing.T) {
	doc := `
contract: 1
name: customer
source:
  kind: sql
  engine: postgres
  dsn_ref: env:TEST_DSN
  table: CUSTOMER
extract:
  shard_bytes: 67108864
  tokenize_workers: 6
  vault_concurrency: 8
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
	path := filepath.Join(t.TempDir(), "contract.yaml")
	if err := os.WriteFile(path, []byte(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEST_DSN", "postgres://u:p@h/db")

	c, err := Load(path)
	if err != nil {
		t.Fatal(err)
	}
	if c.Extract.TokenizeWorkers != 6 {
		t.Errorf("extract.tokenize_workers parsed as %d, want 6",
			c.Extract.TokenizeWorkers)
	}
	if c.Extract.VaultConcurrency != 8 {
		t.Errorf("extract.vault_concurrency parsed as %d, want 8",
			c.Extract.VaultConcurrency)
	}
	if c.Extract.ShardBytes != 67108864 {
		t.Errorf("extract.shard_bytes parsed as %d, want 67108864",
			c.Extract.ShardBytes)
	}
}
