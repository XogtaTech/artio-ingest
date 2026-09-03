package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/XogtaTech/snook-obs/trace"
	"github.com/XogtaTech/snook-tokstage"
	"github.com/XogtaTech/snook-tokstage/tokclient"
	keyringclient "github.com/xogtatech/keyring/client"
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
	// The key vault is a different service from the PCI vault, in a different
	// network zone, with different credentials and its own concurrency budget.
	KeyringURIEnv  = "SNOOK_KEYRING_URI"
	KeyringAuthEnv = "SNOOK_KEYRING_AUTH"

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

// addVaultConcurrencyFlag registers -custody-concurrency: how many tokenize
// requests may be in flight to Custody at once.
//
// Separate from -tokenize-workers because the two budgets constrain different
// things. FPE is arithmetic on this machine and its limit is the host's CPU;
// the vault is a round trip to a shared service, where the limit is that
// service's capacity and the other callers using it. A number that is right for
// one is not evidence about the other.
func addVaultConcurrencyFlag(fs *flag.FlagSet) *int {
	return fs.Int("custody-concurrency", 0,
		"tokenize requests in flight to snook-custody at once (0 uses the "+
			"default of 2); the load this run puts on the PCI vault")
}

// addKeyringConcurrencyFlag registers -keyring-concurrency: how many key
// requests may be in flight to Keyring at once.
//
// Its own budget rather than a share of Custody's, because they are two
// services and not two endpoints of one. They sit in different network zones —
// PII may need exposure to a cloud that cardholder data must not reach — under
// different custodians, with different capacity and different other callers. A
// number tuned against a vault holding 33M tokens is not evidence about a key
// vault holding one row per person.
//
// It also fails differently. Custody refuses to mint without a synchronous
// standby and so does Keyring, but a pipeline can be configured to carry on
// past a Keyring outage and never past a Custody one. Sharing one number would
// make the safer service's budget govern the one that is allowed to degrade.
func addKeyringConcurrencyFlag(fs *flag.FlagSet) *int {
	return fs.Int("keyring-concurrency", 0,
		"key requests in flight to keyring at once (0 uses the default of 2); "+
			"the load this run puts on the key vault, budgeted separately from "+
			"the PCI vault because they are different services")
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
func buildStage(spec, dataset string, workers, custodyConc, keyringConc, vaultWindow int) (*tokstage.Stage, error) {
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
	// A key vault client only when there is somewhere to talk to. tokstage
	// refuses an encrypt column without one unless the contract declared the
	// column skippable, rather than writing it in the clear.
	//
	// Its concurrency is keyringConc and never custodyConc: two services, two
	// zones, two capacities.
	var keys tokstage.KeyVault
	if uri := strings.TrimSpace(os.Getenv(KeyringURIEnv)); uri != "" {
		k, err := keyringclient.New(keyringclient.Options{
			Endpoint: uri, Auth: os.Getenv(KeyringAuthEnv),
			Concurrency: keyringConc, Window: vaultWindow,
			HTTPClient: tracedClient(keyringConc, 60*time.Second),
			// The dataset travels with every request so a later erasure can
			// name which datasets hold this subject's ciphertext, from what
			// the vault observed rather than what someone reconstructed.
			Dataset: dataset,
		})
		if err != nil {
			return nil, err
		}
		keys = keyringAdapter{k}
	}

	var vault tokstage.Vault
	if uri := strings.TrimSpace(os.Getenv(VaultURIEnv)); uri != "" {
		v, err := tokclient.New(tokclient.Options{
			Endpoint: uri, Auth: os.Getenv(VaultAuthEnv),
			Path: os.Getenv(VaultPathEnv), Concurrency: custodyConc, Window: vaultWindow,
			HTTPClient: tracedClient(custodyConc, 60*time.Second),
		})
		if err != nil {
			return nil, err
		}
		vault = v
	}

	stage, err := tokstage.New(tokstage.Options{
		Dataset: dataset, Columns: cols, Key: key,
		Vault: vault, KeyVault: keys, Workers: workers,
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

// keyringAdapter satisfies tokstage's KeyVault with the keyring client, so
// neither package has to import the other's types.
//
// A pass-through now that the vault does the sealing: there is no key to carry
// across the boundary, which is why the adapter no longer converts anything.
type keyringAdapter struct{ c *keyringclient.Client }

func (a keyringAdapter) Encrypt(
	ctx context.Context, subjects, values []string, determinism string,
) ([]string, error) {
	return a.c.Encrypt(ctx, subjects, values, determinism)
}

// tracedClient is the HTTP client the vault and keyring clients use: the
// same idle-connection tuning they would apply themselves, plus a transport
// that carries the trace. snook-run hands this process its step's span in
// TRACEPARENT; every vault and keyring call then lands under that step in
// the trace, which is what turns "the run was slow" into "the vault was".
// With no TRACEPARENT and no OTLP endpoint the transport is a pass-through.
func tracedClient(conc int, timeout time.Duration) *http.Client {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	if conc <= 0 {
		conc = 1
	}
	tr.MaxIdleConnsPerHost = conc
	parent, _ := trace.ParentFromEnv()
	return &http.Client{Timeout: timeout, Transport: trace.TransportUnder(tracer(), tr, parent)}
}

var (
	tracerOnce sync.Once
	tracerProv *trace.Provider
)

// tracer is the process tracer, built once from the OTEL_* environment.
// It is flushed by flushTraces on the way out of main.
func tracer() *trace.Provider {
	tracerOnce.Do(func() { tracerProv, _ = trace.FromEnv("snook-extract") })
	return tracerProv
}

// flushTraces exports whatever is buffered; call it before exiting.
func flushTraces() {
	if tracerProv == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = tracerProv.Shutdown(ctx)
}
