package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func framingDoc(source, extract string) string {
	return `
contract: 1
name: customer
source:
  kind: unload
  copybook: /tmp/cust.cpy
  data: /tmp/cust.dat
  code_page: cp037
` + source + `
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

func loadFramingDoc(t *testing.T, source, extract string) (*Contract, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "contract.yaml")
	if err := os.WriteFile(path, []byte(framingDoc(source, extract)), 0o600); err != nil {
		t.Fatal(err)
	}
	return Load(path)
}

// An EBCDIC file may be fixed, RDW or BDW. There was no field for it, so every
// contract decoded as fixed — a variable-length source produced plausible
// rubbish rather than an error.
func TestEBCDICIsNotAssumedFixed(t *testing.T) {
	c, err := loadFramingDoc(t, "  encoding: ebcdic\n  record_format: rdw\n", "")
	if err != nil {
		t.Fatal(err)
	}
	if c.Source.RecordFormat != "rdw" {
		t.Fatalf("source.record_format parsed as %q, want rdw", c.Source.RecordFormat)
	}
	if c.Source.Encoding != "ebcdic" {
		t.Fatalf("framing changed the encoding to %q", c.Source.Encoding)
	}
}

// Omitted means fixed, the common case, stated rather than inherited from a
// zero value further down.
func TestOmittedFramingIsFixed(t *testing.T) {
	c, err := loadFramingDoc(t, "", "")
	if err != nil {
		t.Fatal(err)
	}
	if c.Source.RecordFormat != "fixed" {
		t.Fatalf("default record_format is %q, want fixed", c.Source.RecordFormat)
	}
}

func TestAnUnknownFramingIsRefused(t *testing.T) {
	_, err := loadFramingDoc(t, "  record_format: vsam\n", "")
	if err == nil {
		t.Fatal("accepted an unknown record_format")
	}
	if !strings.Contains(err.Error(), "fixed|rdw|bdw") {
		t.Fatalf("refusal does not say what is valid: %v", err)
	}
}

// Splitting is arithmetic: RDW and BDW carry their length in the record, so a
// range boundary cannot be computed without scanning for it. Refused when the
// contract is read, not after the source has been touched.
func TestParallelDecodeIsRefusedOnVariableRecords(t *testing.T) {
	_, err := loadFramingDoc(t, "  record_format: bdw\n", "  decode_workers: 8\n")
	if err == nil {
		t.Fatal("accepted parallel decode on variable-length records")
	}
	if !strings.Contains(err.Error(), "decode_workers") {
		t.Fatalf("refusal does not name the setting: %v", err)
	}
}

// The restriction is on the framing, not the encoding: EBCDIC with fixed
// records splits like any other fixed file.
func TestParallelDecodeStaysAvailableOnFixedEBCDIC(t *testing.T) {
	c, err := loadFramingDoc(t,
		"  encoding: ebcdic\n  record_format: fixed\n", "  decode_workers: 8\n")
	if err != nil {
		t.Fatalf("refused parallel decode on fixed EBCDIC: %v", err)
	}
	if c.Extract.DecodeWorkers != 8 {
		t.Fatalf("decode_workers parsed as %d, want 8", c.Extract.DecodeWorkers)
	}
}
