package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-obs/trace"
	"github.com/xogtatech/artio-ingest/artio-tokstage"
	"github.com/xogtatech/artio-ingest/artio-tokstage/tokclient"
	keyringclient "github.com/xogtatech/artio-keyring/client"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// FPEKeyEnv names the FF1 key, hex encoded: read from the file
// ARTIO_FPE_KEY_FILE names, or from ARTIO_FPE_KEY itself under
// -allow-env-secrets (secretenv).
//
// By reference and never in argv, exactly as the DSN is: argv is recorded in
// the run manifest and visible in a process list. §8.1 puts the key in the
// environment or OpenBao, on the source system, so the material that protects
// the data never travels with it.
const FPEKeyEnv = "ARTIO_FPE_KEY"

// The vault endpoint and its credential, by reference for the same reason:
// §8.1 puts vault-token behind a licensed endpoint, and the address of that
// endpoint is deployment configuration rather than pipeline configuration.
const (
	// The key vault is a different service from the PCI vault, in a different
	// network zone, with different credentials and its own concurrency budget.
	KeyringURIEnv  = "ARTIO_KEYRING_URI"
	KeyringAuthEnv = "ARTIO_KEYRING_AUTH"

	VaultURIEnv  = "ARTIO_VAULT_URI"
	VaultAuthEnv = "ARTIO_VAULT_AUTH"
	// Which door. tokenizesvc serves /v1/batch/tokenize; the gateway — the
	// front door a source system should be able to reach — proxies
	// /v1/tokenize. Both take an array and return positional tokens.
	VaultPathEnv = "ARTIO_VAULT_PATH"

	// How this source system verifies each vault, and what it presents when
	// the vault asks who is calling. By reference like everything else here:
	// a certificate path is deployment configuration, and the key it names
	// must not be in a manifest or a process list.
	//
	// Both vaults are separate services with separate certificates, so each
	// has its own three. A deployment where one estate CA signs everything
	// points all six at the same files, which is a deployment's decision
	// rather than this tool's assumption.
	KeyringCAEnv   = "ARTIO_KEYRING_CA"
	KeyringCertEnv = "ARTIO_KEYRING_CLIENT_CERT"
	KeyringKeyEnv  = "ARTIO_KEYRING_CLIENT_KEY"

	VaultCAEnv   = "ARTIO_VAULT_CA"
	VaultCertEnv = "ARTIO_VAULT_CLIENT_CERT"
	VaultKeyEnv  = "ARTIO_VAULT_CLIENT_KEY"
)

// addTokenizeFlag registers -tokenize: the contract's tokenization columns,
// verbatim JSON, so the declaration that was authored is the one applied.
//
// It registers -allow-env-secrets and -require-secret-files beside it, since
// the stage is what reads this command's secrets: ARTIO_FPE_KEY,
// ARTIO_KEYRING_AUTH and ARTIO_VAULT_AUTH come from their _FILE form unless
// the operator opted in to the environment.
func addTokenizeFlag(fs *flag.FlagSet) *string {
	applySecretMode = secretenv.AddFlags(fs)
	return fs.String("tokenize", "",
		"contract tokenization columns as JSON; applied to values before they are written")
}

// applySecretMode applies the secret flags of the one subcommand this process
// runs. Unset, the mode comes from the environment alone.
var applySecretMode = func() error { return nil }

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
// requests may be in flight to Artio Custody at once.
//
// Separate from -tokenize-workers because the two budgets constrain different
// things. FPE is arithmetic on this machine and its limit is the host's CPU;
// the vault is a round trip to a shared service, where the limit is that
// service's capacity and the other callers using it. A number that is right for
// one is not evidence about the other.
func addVaultConcurrencyFlag(fs *flag.FlagSet) *int {
	return fs.Int("custody-concurrency", 0,
		"tokenize requests in flight to artio-custody at once (0 uses the "+
			"default of 2); the load this run puts on the PCI vault")
}

// addKeyringConcurrencyFlag registers -keyring-concurrency: how many key
// requests may be in flight to Artio Keyring at once.
//
// Its own budget rather than a share of Artio Custody's, because they are two
// services and not two endpoints of one. They sit in different network zones —
// PII may need exposure to a cloud that cardholder data must not reach — under
// different custodians, with different capacity and different other callers. A
// number tuned against a vault holding 33M tokens is not evidence about a key
// vault holding one row per person.
//
// It also fails differently. Artio Custody refuses to mint without a synchronous
// standby and so does Artio Keyring, but a pipeline can be configured to carry on
// past a Artio Keyring outage and never past a Artio Custody one. Sharing one number would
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

// InFlightPerWorker and MaxVaultInFlight size a vault budget against the
// decode fan-out.
//
// Eight, from the measured latency distribution rather than taste. Throughput
// is concurrency over latency: at the 706ms mean of the Sep 2026 run a budget
// of 64 predicts 72.5k values/s and 87k was measured, so the model holds. The
// same arithmetic puts 56 workers x4 at ~254k and x8 at ~508k, and the target
// is 400k. Four was the cautious number; it is also the one that misses.
//
// The ceiling matters as much as the multiplier: a vault is a shared service,
// and an extract that opens a thousand concurrent requests is a denial of
// service to everything else using it. 512 is the most any one run may take.
const (
	InFlightPerWorker = 8
	MaxVaultInFlight  = 512
)

// vaultBudget sizes a vault's in-flight budget for a run that decodes in
// parallel.
//
// The budget is per-process, not per-worker: tokclient's semaphore "bounds
// requests in flight across the client, not per call". So a flat number shared
// by N decode workers is that number divided by N requests each, and at the
// defaults that is about one. Every worker then blocks on its own single round
// trip and the parallel decode collapses into a serial chain of them. Measured
// on 112 cores: 56 workers delivering ~1.5k rows/s each against ~25k rows/s of
// decode capacity apiece, with the vault idle and capable of 2.4M rows/s.
//
// An explicit flag still wins. An operator capping what a shared vault sees
// must be able to, and this must not quietly overrule them.
func vaultBudget(flag, decodeWorkers int) int {
	if flag > 0 {
		return flag
	}
	if decodeWorkers < 2 {
		return 0 // one worker: the library default is right
	}
	b := decodeWorkers * InFlightPerWorker
	if b > MaxVaultInFlight {
		b = MaxVaultInFlight
	}
	return b
}

// MaxKeyringInFlightPerPipeline caps the keyring budget vaultBudget derives
// for one pipeline.
//
// Artio Keyring's connection pool is finite, and overrunning it is not a slowdown:
// on the estate-lab benchmark 896 concurrent callers against a pool of 600
// deadlocked the keyring connection pool. 128 per pipeline keeps several
// pipelines on one keyring inside the pool. Artio Custody's budget is
// not capped here; MaxVaultInFlight still bounds both.
const MaxKeyringInFlightPerPipeline = 128

// keyringBudget is vaultBudget for the key vault: the same derivation, capped
// at MaxKeyringInFlightPerPipeline. An explicit flag still wins, as it does in
// vaultBudget — the operator setting it is making that decision on purpose.
func keyringBudget(flag, decodeWorkers int) int {
	b := vaultBudget(flag, decodeWorkers)
	if flag <= 0 && b > MaxKeyringInFlightPerPipeline {
		b = MaxKeyringInFlightPerPipeline
	}
	return b
}

// buildStage returns the stage for this run, or nil when nothing is declared.
//
// dataset names the contract, which is what a `dataset`-scoped tweak is scoped
// to — so the same value tokenizes alike across every column of one pipeline
// and differently in another, unless the author asks for `shared`.

// envInt reads a tuning override, returning 0 (meaning "the library default")
// when it is unset or unusable.
func envInt(name string) int {
	v := strings.TrimSpace(os.Getenv(name))
	if v == "" {
		return 0
	}
	n, err := strconv.Atoi(v)
	if err != nil || n <= 0 {
		return 0
	}
	return n
}

// envDuration reads a timeout override the same way.
func envDuration(name string, fallback time.Duration) time.Duration {
	v := strings.TrimSpace(os.Getenv(name))
	if v == "" {
		return fallback
	}
	d, err := time.ParseDuration(v)
	if err != nil || d <= 0 {
		return fallback
	}
	return d
}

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

	if err := applySecretMode(); err != nil {
		return nil, err
	}
	fpeKey, err := secretenv.Get(FPEKeyEnv)
	if err != nil {
		return nil, err
	}
	keyringAuth, err := secretenv.Get(KeyringAuthEnv)
	if err != nil {
		return nil, err
	}
	vaultAuth, err := secretenv.Get(VaultAuthEnv)
	if err != nil {
		return nil, err
	}

	var key []byte
	if raw := strings.TrimSpace(fpeKey); raw != "" {
		k, err := hex.DecodeString(raw)
		if err != nil {
			return nil, fmt.Errorf("%s is not hex: %w", FPEKeyEnv, err)
		}
		if len(k) != tokstage.FPEKeyLen {
			return nil, fmt.Errorf(
				"%s decodes to %d bytes; it must be %d (AES-256, 64 hex characters)",
				FPEKeyEnv, len(k), tokstage.FPEKeyLen)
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
		tlsCfg, err := estateTLS(KeyringURIEnv, uri, KeyringCAEnv, KeyringCertEnv, KeyringKeyEnv)
		if err != nil {
			return nil, err
		}
		keyringHTTP, err := tracedClient(keyringConc, envDuration("ARTIO_KEYRING_TIMEOUT", 60*time.Second), tlsCfg)
		if err != nil {
			return nil, err
		}
		k, err := keyringclient.New(keyringclient.Options{
			Endpoint: uri, Auth: keyringAuth,
			Concurrency: keyringConc, Window: vaultWindow,
			// The ceiling on how many requests can actually be in flight:
			// plan() never makes more parts than n/MinPerRequest.
			MinPerRequest: envInt("ARTIO_KEYRING_MIN_PER_REQUEST"),
			// Bounds a whole batch, every attempt and wait together. The
			// default is 90s, which a large -batch-rows exceeds on a cold
			// vault: the run dies with "context deadline exceeded" on the
			// keyring column while every service involved is healthy.
			MaxElapsed: envDuration("ARTIO_KEYRING_MAX_ELAPSED", 0),
			HTTPClient: keyringHTTP,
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
		tlsCfg, err := estateTLS(VaultURIEnv, uri, VaultCAEnv, VaultCertEnv, VaultKeyEnv)
		if err != nil {
			return nil, err
		}
		vaultHTTP, err := tracedClient(custodyConc, envDuration("ARTIO_VAULT_TIMEOUT", 60*time.Second), tlsCfg)
		if err != nil {
			return nil, err
		}
		v, err := tokclient.New(tokclient.Options{
			Endpoint: uri, Auth: vaultAuth,
			Path: os.Getenv(VaultPathEnv), Concurrency: custodyConc, Window: vaultWindow,
			MinPerRequest: envInt("ARTIO_VAULT_MIN_PER_REQUEST"),
			MaxElapsed:    envDuration("ARTIO_VAULT_MAX_ELAPSED", 0),
			HTTPClient:    vaultHTTP,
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
// that carries the trace. artio-run hands this process its step's span in
// TRACEPARENT; every vault and keyring call then lands under that step in
// the trace, which is what turns "the run was slow" into "the vault was".
// With no TRACEPARENT and no OTLP endpoint the transport is a pass-through.
// The proxy rule is proxy.go's.
func tracedClient(conc int, timeout time.Duration, tlsCfg *tls.Config) (*http.Client, error) {
	tr, err := ProxyTransport()
	if err != nil {
		return nil, err
	}
	if conc <= 0 {
		conc = 1
	}
	tr.MaxIdleConnsPerHost = conc
	tr.TLSClientConfig = tlsCfg
	parent, _ := trace.ParentFromEnv()
	return &http.Client{Timeout: timeout, Transport: trace.TransportUnder(tracer(), tr, parent), CheckRedirect: SameOrigin}, nil
}

var (
	tracerOnce sync.Once
	tracerProv *trace.Provider
)

// tracer is the process tracer, built once from the OTEL_* environment.
// It is flushed by flushTraces on the way out of main.
func tracer() *trace.Provider {
	tracerOnce.Do(func() {
		var err error
		tracerProv, err = trace.FromEnv("artio-extract")
		// No endpoint is the quiet default. Anything else (a credential header
		// refused under the strict-secrets rule, say) is worth saying once.
		if err != nil && !errors.Is(err, trace.ErrNoEndpoint) {
			fmt.Fprintln(os.Stderr, "artio-extract: tracing is off:", err)
		}
	})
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

// estateTLS is how this source system talks to one vault over TLS, or nil when
// the endpoint is plain http — allowed only to a loopback address with
// ARTIO_ALLOW_LOOPBACK_HTTP=1, a single-host development environment
// (endpoint.go). Plain http to any other host is refused.
//
// An https endpoint with no CA named is refused rather than verified against
// the system roots. The estate's certificates come from the estate's own CA;
// falling back would turn a configuration mistake into a handshake error at
// the first card, and the message would be about certificates rather than
// about the variable nobody set.
func estateTLS(name, endpoint, caEnv, certEnv, keyEnv string) (*tls.Config, error) {
	ca := strings.TrimSpace(os.Getenv(caEnv))
	cert := strings.TrimSpace(os.Getenv(certEnv))
	key := strings.TrimSpace(os.Getenv(keyEnv))

	if err := CheckArtioEndpoint(name, endpoint); err != nil {
		return nil, err
	}
	if !strings.HasPrefix(strings.ToLower(strings.TrimSpace(endpoint)), "https://") {
		if ca != "" || cert != "" || key != "" {
			return nil, fmt.Errorf("%s is plaintext, but %s, %s or %s is set",
				endpoint, caEnv, certEnv, keyEnv)
		}
		return nil, nil
	}
	if ca == "" {
		return nil, fmt.Errorf("%s is https, so %s must name the estate CA", endpoint, caEnv)
	}
	pem, err := os.ReadFile(ca) // #nosec G304 G703 -- ca is the estate CA file named by ARTIO_KEYRING_CA or ARTIO_VAULT_CA (estateTLS's caEnv); only parsed as PEM roots
	if err != nil {
		return nil, fmt.Errorf("%s: %w", caEnv, err)
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("%s: %s contains no usable certificates", caEnv, ca)
	}
	// TLS 1.3, which Custody and Keyring require: it carries the hybrid
	// post-quantum key exchange.
	cfg := &tls.Config{MinVersion: tls.VersionTLS13, RootCAs: pool}
	switch {
	case cert == "" && key == "":
	case cert == "" || key == "":
		return nil, fmt.Errorf("%s and %s go together", certEnv, keyEnv)
	default:
		pair, err := tls.LoadX509KeyPair(cert, key)
		if err != nil {
			return nil, fmt.Errorf("client certificate: %w", err)
		}
		cfg.Certificates = []tls.Certificate{pair}
	}
	return cfg, nil
}
