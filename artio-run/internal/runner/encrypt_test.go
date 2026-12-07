package runner

import (
	"encoding/json"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// The encrypt declaration reaches artio-extract with its subject, so the
// stage can fetch the right person's key.
func TestEncryptColumnsTravelWithTheirSubject(t *testing.T) {
	c := testContract(contract.FlowExtractIngest, "/tmp/x.parquet")
	c.Tokenization = &contract.Tokenization{Vault: "v", FailPolicy: "closed", Columns: []contract.TokenColumn{
		{Name: "first_name", Class: contract.ClassPII, Mode: contract.ModeEncrypt,
			SubjectColumn: "customer_id", SubjectType: "customer", Determinism: "subject", OnUnavailable: "fail"},
		{Name: "card_number", Class: contract.ClassPCI, Mode: contract.ModeVaultToken},
	}}
	var cols []map[string]any
	if err := json.Unmarshal([]byte(tokenizeSpec(c)), &cols); err != nil {
		t.Fatal(err)
	}
	enc := cols[0]
	for k, want := range map[string]string{"mode": "encrypt", "subject_column": "customer_id", "subject_type": "customer", "determinism": "subject", "on_unavailable": "fail"} {
		if enc[k] != want {
			t.Errorf("%s = %v, want %s", k, enc[k], want)
		}
	}
	if _, has := cols[1]["subject_column"]; has {
		t.Error("a vault-token column carries a subject it does not use")
	}
	p := summarizeProtection(c)
	if len(p.Encrypt) != 1 || p.Encrypt[0] != "first_name" || len(p.VaultToken) != 1 {
		t.Fatalf("protection summary %+v", p)
	}
}
