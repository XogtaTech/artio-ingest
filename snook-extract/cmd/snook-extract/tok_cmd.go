package main

import (
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/XogtaTech/snook-tokstage"
	"github.com/XogtaTech/snook-tokstage/tokclient"
)

// FPEKeyEnv names the environment variable holding the FF1 key, hex encoded.
//
// By reference and never in argv, exactly as the DSN is: argv is recorded in
// the run manifest and visible in a process list. §8.1 puts the key in the
// environment or OpenBao, on the source system, so the material that protects
// the data never travels with it.
const FPEKeyEnv = "SNOOK_FPE_KEY"

// The vault endpoint and its credential, by reference for the same reason:
// §8.1 puts vault-token behind a licensed endpoint, and the address of that
// endpoint is deployment configuration rather than pipeline configuration.
const (
	VaultURIEnv  = "SNOOK_VAULT_URI"
	VaultAuthEnv = "SNOOK_VAULT_AUTH"
	// Which door. tokenizesvc serves /v1/batch/tokenize; the gateway — the
	// front door a source system should be able to reach — proxies
	// /v1/tokenize. Both take an array and return positional tokens.
	VaultPathEnv = "SNOOK_VAULT_PATH"
)

// addTokenizeFlag registers -tokenize: the contract's tokenization columns,
// verbatim JSON, so the declaration that was authored is the one applied.
func addTokenizeFlag(fs *flag.FlagSet) *string {
	return fs.String("tokenize", "",
		"contract tokenization columns as JSON; applied to values before they are written")
}

// addTokenizeWorkersFlag registers -tokenize-workers: how much of the source
// system's CPU the tokenizer may take.
//
// Authored alongside -shard-bytes and for the same reason. Shard size is the
// memory budget and this is the CPU budget, and both belong to the operator who
// knows what else that host is doing — this job runs on their database server,
// not on infrastructure we asked them to stand up.
func addTokenizeWorkersFlag(fs *flag.FlagSet) *int {
	return fs.Int("tokenize-workers", 0,
		"goroutines used to tokenize one batch (0 uses the default of 4); "+
			"the CPU budget on the source system")
}

// addVaultConcurrencyFlag registers -vault-concurrency: how many tokenize
// requests may be in flight at once.
//
// Separate from -tokenize-workers because the two budgets constrain different
// things. FPE is arithmetic on this machine and its limit is the host's CPU;
// the vault is a round trip to a shared service, where the limit is that
// service's capacity and the other callers using it. A number that is right for
// one is not evidence about the other.
func addVaultConcurrencyFlag(fs *flag.FlagSet) *int {
	return fs.Int("vault-concurrency", 0,
		"tokenize requests in flight at once (0 uses the default of 4); "+
			"the load this run puts on the vault")
}

// addVaultWindowFlag registers -vault-window: the most values one tokenize
// request carries.
//
// This is the budget that had no name, and it governs the thing that turned out
// to matter most on the assign path. One request is one transaction, and one
// transaction is one synchronous replication round trip — so the window is the
// commit granularity of the whole minting path, and how often the vault's
// primary stops to wait for its standby.
//
// It defaults to tokclient.Window, which is 10k because §4.1 suggests 10k. That
// is a suggestion and not a limit the engine enforces: the endpoint bounds a
// body by bytes, 64MiB against a PAN of about twenty characters.
func addVaultWindowFlag(fs *flag.FlagSet) *int {
	return fs.Int("vault-window", 0,
		"values carried by one tokenize request (0 uses the default of 10000); "+
			"one request is one transaction, so this sets how often the vault's "+
			"primary waits for its standby")
}

// buildStage returns the stage for this run, or nil when nothing is declared.
//
// dataset names the contract, which is what a `dataset`-scoped tweak is scoped
// to — so the same value tokenizes alike across every column of one pipeline
// and differently in another, unless the author asks for `shared`.
func buildStage(spec, dataset string, workers, vaultConc, vaultWindow int) (*tokstage.Stage, error) {
	if strings.TrimSpace(spec) == "" {
		return nil, nil
	}
	var cols []tokstage.Column
	if err := json.Unmarshal([]byte(spec), &cols); err != nil {
		return nil, fmt.Errorf("-tokenize: %w", err)
	}
	if len(cols) == 0 {
		return nil, nil
	}

	var key []byte
	if raw := strings.TrimSpace(os.Getenv(FPEKeyEnv)); raw != "" {
		k, err := hex.DecodeString(raw)
		if err != nil {
			return nil, fmt.Errorf("%s is not hex: %w", FPEKeyEnv, err)
		}
		switch len(k) {
		case 16, 24, 32:
		default:
			return nil, fmt.Errorf(
				"%s decodes to %d bytes; AES needs 16, 24 or 32", FPEKeyEnv, len(k))
		}
		key = k
	}

	// A vault client only when there is somewhere to talk to. tokstage refuses
	// a vault-token column without one rather than writing it in the clear, so
	// a missing endpoint fails the run with a message naming the column.
	var vault tokstage.Vault
	if uri := strings.TrimSpace(os.Getenv(VaultURIEnv)); uri != "" {
		v, err := tokclient.New(tokclient.Options{
			Endpoint: uri, Auth: os.Getenv(VaultAuthEnv),
			Path: os.Getenv(VaultPathEnv), Concurrency: vaultConc, Window: vaultWindow,
		})
		if err != nil {
			return nil, err
		}
		vault = v
	}

	stage, err := tokstage.New(tokstage.Options{
		Dataset: dataset, Columns: cols, Key: key, Vault: vault, Workers: workers,
	})
	if err != nil {
		// A stage that cannot be built is a run that must not happen: the
		// contract says these columns are protected, and proceeding would write
		// them in the clear under a document that claims otherwise.
		if key == nil {
			return nil, fmt.Errorf("%w (set %s to the FF1 key, hex encoded)", err, FPEKeyEnv)
		}
		if vault == nil {
			return nil, fmt.Errorf("%w (set %s to the vault endpoint)", err, VaultURIEnv)
		}
		return nil, err
	}
	if !stage.Any() {
		return nil, nil
	}
	return stage, nil
}

// tokenizerFor adapts the stage to the write path's interface, returning a
// genuinely nil interface when there is nothing to do — a typed nil pointer in
// a non-nil interface would make every `tok != nil` check in the writer true.
func tokenizerFor(s *tokstage.Stage) interface {
	Names() []string
	Protects(string) bool
	ApplyColumn(string, []string, []bool) ([]string, error)
} {
	if s == nil {
		return nil
	}
	return s
}
