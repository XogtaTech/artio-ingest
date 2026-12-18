package contract

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A valid contract is not by itself one its destination admits. Classification
// stays flexible (a pii column may be carried in the clear, a pci one with an
// acknowledgement), and the destination's egress policy decides whether that
// column may reach it at all.

// resetEgress clears the run's stated policy, so one test's -egress does not
// leak into the next.
func resetEgress(t *testing.T) {
	t.Helper()
	egressMu.Lock()
	egressRun, egressSet = "", false
	egressMu.Unlock()
	t.Setenv(EgressEnv, "")
	t.Cleanup(func() {
		egressMu.Lock()
		egressRun, egressSet = "", false
		egressMu.Unlock()
	})
}

// acknowledgedClearCard is the hardest case to refuse on purpose: unprotected
// cardholder data that somebody has signed for. The signature makes it a valid
// contract; it does not make it admissible everywhere.
func acknowledgedClearCard() *Tokenization {
	return tokenized(
		TokenColumn{Name: "pan", Class: ClassPCI, Mode: ModeVaultToken},
		TokenColumn{
			Name: "legacy_card", Class: ClassPCI, Mode: ModeNone,
			Descoping:         "none",
			UnprotectedReason: "legacy reconciliation feed",
			AcknowledgedBy:    "data-owner",
			AcknowledgedAt:    "2026-08-12T09:00:00Z",
		},
	)
}

const tokenizationYAML = `tokenization:
  vault: vault-prod
  fail_policy: closed
  columns:
    - name: CUSTOMER_ID
      class: pci
      mode: none
      descoping: none
      unprotected_reason: legacy reconciliation feed
      acknowledged_by: data-owner
      acknowledged_at: "2026-08-12T09:00:00Z"
`

// onSiteLake is the local demo's lake: an object store on this site, which no
// URL can tell apart from a cloud bucket, so its catalogs entry says so.
var onSiteLake = map[string]any{
	"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "s3://warehouse/", "egress": "permitted",
		"properties": map[string]string{"uri": "http://localhost:8182"},
	},
}

func loadWithTokenization(t *testing.T, destExtra string, catalogs map[string]any) *Contract {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(path, []byte(namedDoc(destExtra)+tokenizationYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(catalogs)
	cf := filepath.Join(dir, "catalogs.json")
	if err := os.WriteFile(cf, b, 0o600); err != nil {
		t.Fatal(err)
	}
	SetCatalogsFile(cf)
	t.Cleanup(func() { SetCatalogsFile("") })
	c, err := Load(path)
	if err != nil {
		t.Fatalf("the contract itself must stay valid: %v", err)
	}
	return c
}

func TestAcknowledgedClearColumnWorksUnderAPermittedLocalProfile(t *testing.T) {
	resetEgress(t)
	c := loadWithTokenization(t, "", onSiteLake)
	d, err := c.Egress()
	if err != nil {
		t.Fatal(err)
	}
	if d.Policy != EgressPermitted || !strings.Contains(d.Source, `catalog "bank-lake"`) {
		t.Fatalf("on-site lake resolved as %+v, want permitted from its catalogs entry", d)
	}
	if err := c.CheckEgress(); err != nil {
		t.Fatalf("an acknowledged clear column was refused by a permitted lake: %v", err)
	}
}

func TestAcknowledgedClearColumnIsRefusedUnderProtected(t *testing.T) {
	resetEgress(t)
	c := loadWithTokenization(t, "", onSiteLake)
	SetEgress("protected") // the run states it: protected wins over the lake's permitted
	err := c.CheckEgress()
	if err == nil {
		t.Fatal("a protected run admitted a column carried in the clear")
	}
	msg := err.Error()
	for _, want := range []string{`"CUSTOMER_ID"`, "egress policy protected", "-egress", "mode none, acknowledged"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal does not say %q: %v", want, msg)
		}
	}
	// It names the column and the policy and nothing about the column's
	// contents: not the reason, not who signed, not the protected sibling.
	for _, never := range []string{"legacy reconciliation feed", "data-owner", "2026-08-12"} {
		if strings.Contains(msg, never) {
			t.Errorf("refusal carries %q, which is not the column or the policy: %v", never, msg)
		}
	}
}

func TestASilentObjectStoreIsProtectedByDefault(t *testing.T) {
	resetEgress(t)
	// The same lake with nothing said about it: an s3:// warehouse could be in
	// any cloud, so the destination is held to protected.
	c := loadWithTokenization(t, "", localLake)
	d, err := c.Egress()
	if err != nil {
		t.Fatal(err)
	}
	if d.Policy != EgressProtected || !strings.Contains(d.Source, "not a local path") {
		t.Fatalf("silent object store resolved as %+v, want the protected default", d)
	}
	if err := c.CheckEgress(); err == nil {
		t.Fatal("the protected default admitted a clear column")
	}
}

func TestALocalWarehouseIsPermittedByDefault(t *testing.T) {
	resetEgress(t)
	lake := map[string]any{"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "file:///srv/lake",
		"properties": map[string]string{"uri": "http://localhost:8182"},
	}}
	c := loadWithTokenization(t, "", lake)
	d, err := c.Egress()
	if err != nil {
		t.Fatal(err)
	}
	if d.Policy != EgressPermitted {
		t.Fatalf("a destination whose every location is local resolved as %+v", d)
	}
}

func TestTheContractCanOptOutButNotOverAProtectedLake(t *testing.T) {
	resetEgress(t)
	c := loadWithTokenization(t, "  egress: permitted\n", localLake)
	if err := c.CheckEgress(); err != nil {
		t.Fatalf("destination.egress: permitted was not honoured: %v", err)
	}

	pinned := map[string]any{"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "s3://warehouse/", "egress": "protected",
		"properties": map[string]string{"uri": "http://localhost:8182"},
	}}
	c = loadWithTokenization(t, "  egress: permitted\n", pinned)
	err := c.CheckEgress()
	if err == nil {
		t.Fatal("a contract loosened a lake its catalogs entry pinned protected")
	}
	if !strings.Contains(err.Error(), `catalog "bank-lake" in the catalogs file`) {
		t.Errorf("refusal does not say where protected came from: %v", err)
	}
}

func TestARunCannotLoosenAProtectedContract(t *testing.T) {
	resetEgress(t)
	c := patientContract()
	c.Tokenization = acknowledgedClearCard()
	c.Destination.Egress = EgressProtected
	SetEgress("permitted")
	err := c.CheckEgress()
	if err == nil || !strings.Contains(err.Error(), "destination.egress") {
		t.Fatalf("a run's permitted loosened destination.egress: protected: %v", err)
	}
	if !strings.Contains(err.Error(), `"legacy_card"`) || strings.Contains(err.Error(), `"pan"`) {
		t.Errorf("refusal should name the clear column and only it: %v", err)
	}
}

func TestEncryptThatMaySkipIsRefusedUnderProtected(t *testing.T) {
	resetEgress(t)
	c := patientContract()
	c.Tokenization = tokenized(TokenColumn{
		Name: "LAST_NAME", Class: ClassPII, Mode: ModeEncrypt,
		SubjectColumn: "PATIENT_ID", SubjectType: "patient", OnUnavailable: "skip",
	})
	err := c.CheckEgress()
	if err == nil || !strings.Contains(err.Error(), "on_unavailable: skip") {
		t.Fatalf("encrypt with on_unavailable: skip writes clear values when the vault is down, "+
			"and a protected destination admitted it: %v", err)
	}
	c.Tokenization.Columns[0].OnUnavailable = "fail"
	if err := c.CheckEgress(); err != nil {
		t.Fatalf("encrypt that fails closed was refused: %v", err)
	}
}

func TestProtectedAdmitsEveryProtectingMode(t *testing.T) {
	resetEgress(t)
	c := patientContract()
	c.Tokenization = tokenized(
		TokenColumn{Name: "MEMBER_ID", Class: ClassPII, Mode: ModeFPE},
		TokenColumn{Name: "FIRST_NAME", Class: ClassPII, Mode: ModePseudonymize},
		TokenColumn{Name: "LAST_NAME", Class: ClassPII, Mode: ModeMask},
		TokenColumn{Name: "PLAN_CODE", Class: ClassPCI, Mode: ModeVaultToken},
	)
	if err := c.CheckEgress(); err != nil {
		t.Fatalf("protected refused protected columns: %v", err)
	}
}

func TestAnInvalidEgressIsRefused(t *testing.T) {
	resetEgress(t)
	c := patientContract()
	c.Destination.Egress = "open"
	if _, err := c.Egress(); err == nil || !strings.Contains(err.Error(), "protected|permitted") {
		t.Fatalf("egress %q accepted: %v", c.Destination.Egress, err)
	}
}

func TestMirrorsAndTableManagedCatalogsCountAsOffSite(t *testing.T) {
	resetEgress(t)
	lake := map[string]any{
		"bank-lake": map[string]any{
			"kind": "rest", "warehouse": "file:///srv/lake", "also": []string{"cloud"},
			"properties": map[string]string{"uri": "http://localhost:8182"},
		},
		"cloud": map[string]any{
			"kind": "unity", "warehouse": "main", "landing": "@table",
			"properties": map[string]string{"uri": "https://unity.example/api"},
		},
	}
	c := loadWithTokenization(t, "", lake)
	d, err := c.Egress()
	if err != nil {
		t.Fatal(err)
	}
	if d.Policy != EgressProtected || !strings.Contains(d.Source, "cloud") {
		t.Fatalf("a local primary with a cloud also-catalog resolved as %+v", d)
	}
}

func TestLocalPath(t *testing.T) {
	for loc, want := range map[string]bool{
		"/srv/lake": true, "file:///srv/lake": true, ".state/landed": true,
		"s3://warehouse/": false, "gs://b/landed": false, "abfss://c@a/x": false,
		"@table": false, "": false,
	} {
		if got := LocalPath(loc); got != want {
			t.Errorf("LocalPath(%q) = %v, want %v", loc, got, want)
		}
	}
}
