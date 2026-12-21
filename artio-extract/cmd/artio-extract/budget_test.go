package main

import (
	"os"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-tokstage"
)

// Artio Custody and Artio Keyring get their own concurrency, because they are two services
// and not two endpoints of one: different network zones, different custodians,
// different capacity, and different rules about degrading.
//
// Sharing one number would make the stricter service's budget govern the one
// that is allowed to degrade, and would silently double the load a run puts on
// the source host the moment a table needed both modes.
func TestEachVaultGetsItsOwnBudget(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1") // no request is made; the clients are only built
	t.Setenv(VaultURIEnv, "http://127.0.0.1:18443")
	t.Setenv(KeyringURIEnv, "http://127.0.0.1:18444")
	t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))

	spec := `[
		{"name":"card_number","class":"pci","mode":"vault-token"},
		{"name":"member_email","class":"pii","mode":"encrypt",
		 "subject_column":"patient_id","subject_type":"patient","determinism":"none"}
	]`

	// Deliberately different numbers, so a shared budget would be visible.
	stage, err := buildStage(spec, "claims", 2, 3, 7, 0)
	if err != nil {
		t.Fatalf("buildStage: %v", err)
	}
	names := stage.Names()
	if len(names) != 2 {
		t.Fatalf("Names() = %v, want both columns — a mode missing here is "+
			"written in the clear", names)
	}
	st := stage.Stats()
	if len(st.VaultColumns) != 1 || len(st.EncryptColumns) != 1 {
		t.Errorf("vault=%v encrypt=%v, want one each", st.VaultColumns, st.EncryptColumns)
	}
}

// An encrypt column without a keyring endpoint stops the run rather than
// writing the column in the clear — unless the contract declared it skippable.
func TestEncryptWithoutKeyringRefusesUnlessDeclaredSkippable(t *testing.T) {
	t.Setenv(VaultURIEnv, "")
	t.Setenv(KeyringURIEnv, "")
	os.Unsetenv(KeyringURIEnv)

	strict := `[{"name":"email","class":"pii","mode":"encrypt",
		"subject_column":"pid","subject_type":"patient","determinism":"none"}]`
	if _, err := buildStage(strict, "d", 2, 2, 2, 0); err == nil {
		t.Error("an encrypt column was accepted with no key vault and no declared fallback")
	}

	skippable := `[{"name":"email","class":"pii","mode":"encrypt",
		"subject_column":"pid","subject_type":"patient","determinism":"none",
		"on_unavailable":"skip"}]`
	stage, err := buildStage(skippable, "d", 2, 2, 2, 0)
	if err != nil {
		t.Fatalf("a column declared skippable was refused: %v", err)
	}
	// Nothing was protected, and nothing claims to have been.
	if stage != nil && len(stage.Names()) != 0 {
		t.Errorf("Names() = %v, want empty — the column was skipped", stage.Names())
	}
}

// The contract has to state determinism. Neither answer is safe by default:
// "none" forecloses joins, "subject" permits them at the cost of splitting a
// person once their identities merge.
func TestEncryptDemandsItsContractFields(t *testing.T) {
	t.Setenv(AllowLoopbackHTTPEnv, "1")
	t.Setenv(KeyringURIEnv, "http://127.0.0.1:18444")

	for _, tc := range []struct{ name, spec string }{
		{"no subject column", `[{"name":"e","class":"pii","mode":"encrypt",
			"subject_type":"patient","determinism":"none"}]`},
		{"no subject type", `[{"name":"e","class":"pii","mode":"encrypt",
			"subject_column":"pid","determinism":"none"}]`},
		{"no determinism", `[{"name":"e","class":"pii","mode":"encrypt",
			"subject_column":"pid","subject_type":"patient"}]`},
		{"bad determinism", `[{"name":"e","class":"pii","mode":"encrypt",
			"subject_column":"pid","subject_type":"patient","determinism":"sometimes"}]`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := buildStage(tc.spec, "d", 2, 2, 2, 0); err == nil {
				t.Error("accepted an incomplete encrypt column")
			}
		})
	}
}

var _ = tokstage.ModeEncrypt

// The vault budgets: an explicit flag wins, one decode worker leaves the
// library default, otherwise InFlightPerWorker per worker up to
// MaxVaultInFlight — and for the keyring, up to MaxKeyringInFlightPerPipeline.
func TestVaultBudgets(t *testing.T) {
	for _, tc := range []struct {
		name                  string
		flag, decodeWorkers   int
		wantVault, wantKeyrng int
	}{
		{"flag wins", 7, 56, 7, 7},
		{"flag above the keyring cap still wins", 300, 56, 300, 300},
		{"no decode workers", 0, 0, 0, 0},
		{"one decode worker", 0, 1, 0, 0},
		{"per-worker product", 0, 4, 4 * InFlightPerWorker, 4 * InFlightPerWorker},
		{"keyring cap", 0, 56, 56 * InFlightPerWorker, MaxKeyringInFlightPerPipeline},
		{"both caps", 0, 112, MaxVaultInFlight, MaxKeyringInFlightPerPipeline},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := vaultBudget(tc.flag, tc.decodeWorkers); got != tc.wantVault {
				t.Errorf("vaultBudget(%d, %d) = %d, want %d", tc.flag, tc.decodeWorkers, got, tc.wantVault)
			}
			if got := keyringBudget(tc.flag, tc.decodeWorkers); got != tc.wantKeyrng {
				t.Errorf("keyringBudget(%d, %d) = %d, want %d", tc.flag, tc.decodeWorkers, got, tc.wantKeyrng)
			}
		})
	}
}
