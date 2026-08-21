package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func mirrorDoc(dest string) string {
	return `
contract: 1
name: customer
source:
  kind: unload
  copybook: /tmp/cust.cpy
  data: /tmp/cust.dat
  code_page: cp037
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
` + dest + `
  load:
    mode: append
policy:
  schema_check: fingerprint
  on_drift: fail
run:
  flow: direct-ingest
`
}

func loadMirrorDoc(t *testing.T, dest string) (*Contract, error) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "contract.yaml")
	if err := os.WriteFile(path, []byte(mirrorDoc(dest)), 0o600); err != nil {
		t.Fatal(err)
	}
	return Load(path)
}

func TestMirrorsParseFromTheContract(t *testing.T) {
	c, err := loadMirrorDoc(t, "  mirrors:\n    - gs://dr/customer\n    - file:///mnt/vault/customer\n")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Destination.Mirrors) != 2 {
		t.Fatalf("mirrors parsed as %v", c.Destination.Mirrors)
	}
	if c.Destination.Mirrors[0] != "gs://dr/customer" {
		t.Errorf("first mirror is %q", c.Destination.Mirrors[0])
	}
}

// Two writers racing for one object, and a run reporting a copy it does not
// have.
func TestAMirrorNamedTwiceIsRefused(t *testing.T) {
	_, err := loadMirrorDoc(t, "  mirrors:\n    - gs://dr/customer\n    - gs://dr/customer/\n")
	if err == nil {
		t.Fatal("the same mirror was accepted twice")
	}
	if !strings.Contains(err.Error(), "twice") {
		t.Fatalf("refusal does not say why: %v", err)
	}
}

// The primary is not a mirror of itself.
func TestAMirrorEqualToTheLandedPrefixIsRefused(t *testing.T) {
	_, err := loadMirrorDoc(t, "  mirrors:\n    - s3://landing/customer\n")
	if err == nil {
		t.Fatal("the landed prefix was accepted as a mirror of itself")
	}
	if !strings.Contains(err.Error(), "landed prefix") {
		t.Fatalf("refusal does not name the clash: %v", err)
	}
}

func TestAnEmptyMirrorIsRefused(t *testing.T) {
	_, err := loadMirrorDoc(t, "  mirrors:\n    - \"\"\n")
	if err == nil {
		t.Fatal("an empty mirror was accepted")
	}
}

// Absent means one destination, which is what every contract written so far
// says.
func TestNoMirrorsIsTheDefault(t *testing.T) {
	c, err := loadMirrorDoc(t, "")
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Destination.Mirrors) != 0 {
		t.Fatalf("mirrors defaulted to %v", c.Destination.Mirrors)
	}
}
