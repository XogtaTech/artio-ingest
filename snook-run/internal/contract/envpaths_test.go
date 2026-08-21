package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The authored paths are dev's, and dev's are everyone's until an environment
// says otherwise.
func envDoc(paths string) string {
	return `
contract: 1
name: customer
source:
  kind: unload
  copybook: /Users/someone/Desktop/cust.cpy
  data: /Users/someone/Desktop/cust.dat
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
  landed_prefix: file:///tmp/landed
  load:
    mode: append
policy:
  schema_check: fingerprint
  on_drift: fail
run:
  flow: direct-ingest
` + paths
}

func loadEnvDoc(t *testing.T, paths, env string) (*Contract, error) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "contract.yaml")
	if err := os.WriteFile(p, []byte(envDoc(paths)), 0o600); err != nil {
		t.Fatal(err)
	}
	return LoadFor(p, env)
}

const prodPaths = `
paths:
  prod:
    data: /mnt/mainframe/drop/CUSTOMER.EBCDIC
    copybook: /mnt/mainframe/copybooks/customer.cpy
    landed_prefix: s3://prod-landing/customer
`

// The ordinary case, and the one that must not change: no paths block, so what
// was authored is what runs, everywhere.
func TestWithoutAPathsBlockNothingChanges(t *testing.T) {
	for _, env := range []string{"", "prod", "anything"} {
		c, err := loadEnvDoc(t, "", env)
		if err != nil {
			t.Fatalf("env %q: %v", env, err)
		}
		if c.Source.Data != "/Users/someone/Desktop/cust.dat" {
			t.Errorf("env %q rewrote data to %q", env, c.Source.Data)
		}
	}
}

// Authored paths are the default even when other environments are described.
func TestNoEnvironmentSelectedUsesTheAuthoredPaths(t *testing.T) {
	c, err := loadEnvDoc(t, prodPaths, "")
	if err != nil {
		t.Fatal(err)
	}
	if c.Source.Data != "/Users/someone/Desktop/cust.dat" {
		t.Errorf("data is %q, want the authored path", c.Source.Data)
	}
}

func TestASelectedEnvironmentOverridesOnlyWhatItStates(t *testing.T) {
	c, err := loadEnvDoc(t, prodPaths+"    dest_path: /ignored\n", "prod")
	if err != nil {
		t.Fatal(err)
	}
	if c.Source.Data != "/mnt/mainframe/drop/CUSTOMER.EBCDIC" {
		t.Errorf("data is %q", c.Source.Data)
	}
	if c.Source.Copybook != "/mnt/mainframe/copybooks/customer.cpy" {
		t.Errorf("copybook is %q", c.Source.Copybook)
	}
	if c.Destination.LandedPrefix != "s3://prod-landing/customer" {
		t.Errorf("landed_prefix is %q", c.Destination.LandedPrefix)
	}
	if c.Environment != "prod" {
		t.Errorf("environment recorded as %q", c.Environment)
	}
}

// What an environment does not mention, it inherits.
func TestUnstatedPathsAreInherited(t *testing.T) {
	c, err := loadEnvDoc(t, "\npaths:\n  prod:\n    data: /mnt/drop/CUSTOMER\n", "prod")
	if err != nil {
		t.Fatal(err)
	}
	if c.Source.Data != "/mnt/drop/CUSTOMER" {
		t.Errorf("data is %q", c.Source.Data)
	}
	if c.Source.Copybook != "/Users/someone/Desktop/cust.cpy" {
		t.Errorf("copybook was not inherited: %q", c.Source.Copybook)
	}
}

// Running an environment the contract went to the trouble of describing, but
// misspelling it, would otherwise put a laptop path into production.
func TestAnUnknownEnvironmentIsRefusedWhenOthersAreDescribed(t *testing.T) {
	_, err := loadEnvDoc(t, prodPaths, "prd")
	if err == nil {
		t.Fatal("a misspelled environment was accepted")
	}
	if !strings.Contains(err.Error(), "prod") {
		t.Fatalf("refusal does not say what the contract describes: %v", err)
	}
}

// An override is checked exactly like an authored value, not waved through
// because it arrived later.
func TestAnOverrideIsValidatedLikeTheRest(t *testing.T) {
	_, err := loadEnvDoc(t,
		"\npaths:\n  prod:\n    landed_prefix: file:///tmp/landed\n    mirrors: [file:///tmp/landed]\n",
		"prod")
	if err == nil {
		t.Fatal("an override that clashes with itself was accepted")
	}
}
