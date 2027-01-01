// artio-load: Go-native table ingest with chain-of-custody manifests.
package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-obs/version"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	icerest "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/rest"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-dq"
	"github.com/xogtatech/artio-ingest/artio-load/internal/catalogprofile"
	deltaadapter "github.com/xogtatech/artio-ingest/artio-load/internal/delta"
	"github.com/xogtatech/artio-ingest/artio-load/internal/glue"
	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-load/internal/ingest"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
	"github.com/xogtatech/artio-ingest/artio-load/internal/unity"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

func usage() {
	fmt.Fprintf(os.Stderr, `artio-load — table ingest with chain-of-custody manifests

Usage:
  artio-load append -input-manifest <m.json> -object-prefix <s3://.../landed> \
	-table-format iceberg -catalog-provider rest -catalog-uri <uri> -table ns.tbl [options]
  artio-load upsert -input-manifest <m.json> -key <col[,col...]> \
			-table-format iceberg -catalog-provider rest -catalog-uri <uri> -table ns.tbl [options]

Common options:
	-table-format string      iceberg | delta (default iceberg)
	-catalog-provider string  rest | polaris | unity | glue | biglake | sql | hive | path
	                          sql is an Iceberg catalog in a database, and needs
	                          sql.driver and sql.dialect in -catalog-props;
	                          "sqlite" for both gives a catalog in a local file
  -catalog-uri string    catalog endpoint
  -catalog-props string  extra catalog properties: k=v[,k=v...] (credentials etc.)
						 defaults to PUSHPARQ_CATALOG_PROPS
  -table string          table identifier, namespace.table
  -input-manifest string artio-extract manifest for the batch
  -ingest-manifest string output path (default: <input-manifest>.ingest.json)

append options:
  -object-prefix string  object-store prefix where artio-ship landed the files;
                         each manifest part maps to <prefix>/<basename>.
                         @table instead of a URI lands them under the
                         destination table's own data location, which the
                         catalog is asked for (write.data.path, else
                         <location>/data) — the only prefix a Unity Catalog
                         managed table accepts. With
                         -create-if-absent the table is created first and the
                         location the catalog assigns is used.

upsert options:
  -key string            merge key column(s), comma-separated
`)
}

// startProxy reads the proxy variables (a malformed one is refused, a proxy
// in use is announced) and hands the same rule to the iceberg-go fork's REST
// catalog, whose own transports (the catalog's and the OAuth token
// endpoint's) would otherwise use http.ProxyFromEnvironment: no always-direct
// hosts, and a malformed variable ignored (docs/PROXY.md).
func startProxy() (*string, error) {
	p, err := unity.ProxyStartup()
	if err != nil {
		return nil, err
	}
	f, err := unity.ProxyFunc()
	if err != nil {
		return nil, err
	}
	icerest.SetProxy(f)
	return p, nil
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	switch os.Args[1] {
	case "-version", "--version", "version", "-h", "--help", "help":
	default:
		// Before any connection: a malformed proxy variable is refused, a
		// proxy in use is announced, and the ingest manifest records it.
		p, err := startProxy()
		if err != nil {
			fmt.Fprintln(os.Stderr, "artio-load:", err)
			os.Exit(2)
		}
		runProxy = p
	}
	switch os.Args[1] {
	case "append":
		os.Exit(runAppend(os.Args[2:]))
	case "snapshot":
		os.Exit(runSnapshot(os.Args[2:]))
	case "upsert":
		os.Exit(runUpsert(os.Args[2:]))
	case "catalog":
		os.Exit(runCatalog(os.Args[2:]))
	case "watermark":
		os.Exit(runWatermark(os.Args[2:]))
	case "-version", "--version", "version":
		// An installed binary has to be able to say which build it is. Every
		// manifest this platform wrote recorded tool_version "dev", because
		// the field existed and nothing set it.
		fmt.Println(version.String("artio-load"))
		os.Exit(0)
	case "-h", "--help", "help":
		usage()
		os.Exit(0)
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n\n", os.Args[1])
		usage()
		os.Exit(2)
	}
}

// runProxy is the outbound proxy this process uses (redacted), as the ingest
// manifest records it; nil when it connects directly.
var runProxy *string

// ── shared plumbing ───────────────────────────────────────────────────

type commonFlags struct {
	tableFormat, catalogProvider string
	catalogURI, catalogProps     string
	// catalogTLS is "skip-verify" when the catalog's properties turn its
	// certificate check off; recorded in the ingest manifest.
	catalogTLS string
	// createIfAbsent is only ever set because a contract asked for it.
	// Creating a table in a governed catalog is a decision, not a
	// convenience the loader takes on its own.
	createIfAbsent bool

	// schemaEvolution: none | add | force. See ice.EvolveMode.
	schemaEvolution                      string
	table, inputManifest, ingestManifest string

	// businessDate is the day the batch is for, as the orchestrator knows it.
	// It goes onto the snapshot, which is the only place a consumer in
	// another cloud can read it — a run manifest is a file on the machine
	// that ran the load.
	businessDate string

	// classification is the contract's classified columns, published to the
	// catalog so access policies and discovery tooling can see what the
	// contract knows.
	classification, contractName string

	// dq is the contract's column-scoped rules as JSON. artio-run sends them
	// here for the flows that run no extract step, where the files were
	// produced elsewhere. Column checks belong to ingestion, so a file's
	// provenance must not decide whether it is checked.
	dq string

	// verifyRows refuses a batch whose files do not hold the rows its manifest
	// says. artio-run sets it when no extract step counted the rows: it
	// judges the manifest's count, and the manifest is the sender's. A flag
	// of its own, so that an artio-load too old to count refuses the command
	// instead of leaving the count unchecked.
	verifyRows bool

	// runChain says the input manifest's predecessor is the run before it in
	// artio-run's chain, which is not part of what identifies the batch
	// (inmanifest.RunBatchKey). A flag rather than something read from the
	// manifest, so that an artio-load too old to know the difference refuses
	// the command instead of loading a repeated window twice.
	runChain bool

	// applySecretMode applies -allow-env-secrets and -require-secret-files:
	// the Unity token and client secret come from their _FILE form unless the
	// operator opted in to the environment.
	applySecretMode func() error
}

func addCommon(fs *flag.FlagSet) *commonFlags {
	c := &commonFlags{}
	c.applySecretMode = secretenv.AddFlags(fs)
	fs.StringVar(&c.tableFormat, "table-format", "iceberg", "table format")
	fs.StringVar(&c.schemaEvolution, "schema-evolution", "none",
		"what to do when the file has columns the table lacks: none (fail), "+
			"add (append them), force (also permit incompatible changes)")
	fs.StringVar(&c.catalogProvider, "catalog-provider", "", "catalog provider")
	fs.StringVar(&c.catalogURI, "catalog-uri", "", "catalog endpoint")
	fs.BoolVar(&c.createIfAbsent, "create-if-absent", false,
		"create the destination table from the written file when the catalog does not have it")
	fs.StringVar(&c.catalogProps, "catalog-props", "", "extra catalog properties k=v[,k=v]")
	fs.StringVar(&c.table, "table", "", "table identifier namespace.table")
	fs.StringVar(&c.inputManifest, "input-manifest", "", "artio-extract manifest")
	fs.StringVar(&c.businessDate, "business-date", "",
		"the day this batch is for; recorded on the commit so a consumer can "+
			"ask the table how far it has got")
	fs.BoolVar(&c.runChain, "run-chain", false,
		"set by artio-run: the input manifest's predecessor is the run before it, "+
			"not the start of the window, and is left out of the batch key")
	fs.StringVar(&c.ingestManifest, "ingest-manifest", "", "ingest manifest output")
	fs.StringVar(&c.classification, "classification", "",
		"classified columns as name=class:mode[,...], published to the catalog")
	fs.StringVar(&c.contractName, "contract-name", "", "contract name, recorded with the classification")
	fs.StringVar(&c.dq, "dq", "",
		"contract dq.rules as JSON; column-scoped rules are evaluated over the incoming files")
	fs.BoolVar(&c.verifyRows, "verify-rows", false,
		"refuse the batch, before anything is copied or committed, unless its files hold exactly the rows the input manifest states")
	return c
}

// credentialKeyIn names the first secret-bearing property in a props string,
// or "" if there is none.
//
// Matched on the key rather than on the value: a value that looks like a
// password is a guess, and a key named secret-access-key is a fact. The list is
// the properties the catalogs actually read as credentials — see
// internal/ice.applyCredentials — plus the generic words a new provider is
// likely to spell them with.
func credentialKeyIn(props string) string {
	for _, pair := range strings.Split(props, ",") {
		key, _, ok := strings.Cut(strings.TrimSpace(pair), "=")
		if !ok {
			continue
		}
		k := strings.ToLower(strings.TrimSpace(key))
		switch {
		case strings.Contains(k, "secret"), strings.Contains(k, "access-key"),
			strings.Contains(k, "session-token"), strings.Contains(k, "password"),
			strings.Contains(k, "credential"), strings.HasSuffix(k, ".token"),
			strings.Contains(k, "private-key"):
			return key
		}
	}

	return ""
}

// catalogPropsEnv is where the catalog properties arrive when -catalog-props
// is not given: artio-run hands them over as catalogPropsEnv_FILE.
const catalogPropsEnv = "PUSHPARQ_CATALOG_PROPS"

// catalogPropsFromEnv reads the catalog properties from the environment.
//
// Properties that carry a credential (a key named as credentialKeyIn names
// one) are read as every Artio secret is (secretenv): from the owner-only file
// PUSHPARQ_CATALOG_PROPS_FILE names, and from the plain variable only under
// -allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1, with a warning. Properties
// with none (an endpoint, path-style addressing, a warehouse name) are
// configuration and are read from the plain variable as they are, the rule
// artio-extract applies to ARTIO_S3_PROPS.
func catalogPropsFromEnv() (string, error) {
	v := os.Getenv(catalogPropsEnv)
	if v != "" && os.Getenv(catalogPropsEnv+secretenv.FileSuffix) == "" && !propsCarryCredential(v) {
		return v, nil
	}
	return secretenv.Get(catalogPropsEnv)
}

// propsCarryCredential reports whether any key of a props string, in either
// of the forms parseProps reads (JSON or k=v pairs), names a credential.
func propsCarryCredential(raw string) bool {
	for k := range parseProps(raw) {
		if credentialKeyIn(k+"=x") != "" {
			return true
		}
	}
	return credentialKeyIn(raw) != ""
}

func (c *commonFlags) validate() error {
	if err := c.applySecretMode(); err != nil {
		return err
	}
	if c.catalogURI == "" || c.table == "" || c.inputManifest == "" {
		return fmt.Errorf("requires -catalog-uri, -table and -input-manifest")
	}
	if c.ingestManifest == "" {
		c.ingestManifest = c.inputManifest + ".ingest.json"
	}
	if c.catalogProps == "" {
		props, err := catalogPropsFromEnv()
		if err != nil {
			return err
		}
		c.catalogProps = props
	} else if secret := credentialKeyIn(c.catalogProps); secret != "" {
		// A command line is public. Every user on the host can read it out of
		// the process table, it reaches shell history, and process accounting
		// keeps it after the run is over. The `catalog` subcommand has always
		// refused to take properties this way and says why:
		//
		//   Catalog credentials arrive the way they do everywhere else: by
		//   reference, through the environment, never on a command line where
		//   they would sit in a process listing and a shell history.
		//
		// The loading subcommands took them anyway, which made the principle
		// advisory. Endpoints and addressing style stay on the flag because
		// they are not secrets; a key does not.
		return fmt.Errorf(
			"CREDENTIAL_ON_COMMAND_LINE: -catalog-props carries %q, which every user on this "+
				"host can read from the process table. Pass credentials in "+
				"PUSHPARQ_CATALOG_PROPS instead; the flag is for settings such as s3.endpoint "+
				"and s3.path-style-access", secret)
	}
	if c.catalogProvider == "" {
		c.catalogProvider = "rest"
	}
	// The catalog's own choice, honoured and said; a malformed value is
	// refused rather than read as false (ice.SkipVerify).
	skip, err := ice.SkipVerify(c.props())
	if err != nil {
		return err
	}
	if skip {
		c.catalogTLS = "skip-verify"
		fmt.Fprintln(os.Stderr, ice.SkipVerifyWarning(c.catalogURI))
	}
	// Up front, not when it is first needed. Evolution is only consulted on the
	// day the table falls behind, so a typo here would sit dormant for months
	// and then surface as a refusal on exactly the run that needed it to work.
	if _, err := ice.ParseEvolveMode(c.schemaEvolution); err != nil {
		return err
	}
	switch c.tableFormat {
	case "iceberg":
		if _, _, err := catalogprofile.Iceberg(c.catalogProvider, nil); err != nil {
			return err
		}
	case "delta":
		if c.catalogProvider != "path" && c.catalogProvider != "unity" {
			return fmt.Errorf("catalog provider %q does not support delta", c.catalogProvider)
		}
	default:
		return fmt.Errorf("table format %q invalid (iceberg|delta)", c.tableFormat)
	}
	return nil
}

func (c *commonFlags) icebergConfig() (string, map[string]string, error) {
	if c.tableFormat != "iceberg" {
		return "", nil, fmt.Errorf("table format %s is not iceberg", c.tableFormat)
	}
	return catalogprofile.Iceberg(c.catalogProvider, c.props())
}

// declaredProvider is what the contract named, not the protocol it normalises
// onto. Polaris and Unity both speak Iceberg REST and both arrive here as
// "rest" — and that is precisely the distinction that decides whether there is
// a native column-tag API this platform is not writing to.
func (c *commonFlags) declaredProvider() string {
	return c.catalogProvider
}

func (c *commonFlags) deltaTableURI() (string, error) {
	if c.catalogProvider == "path" {
		return c.catalogURI, nil
	}
	if tableURI := c.props()["delta.table-uri"]; tableURI != "" {
		return tableURI, nil
	}
	return "", fmt.Errorf("unity Delta append requires catalog property delta.table-uri from catalog resolution")
}

func (c *commonFlags) props() map[string]string {
	return parseProps(c.catalogProps)
}

// parseProps reads catalog properties as JSON, falling back to comma-separated
// key=value pairs.
//
// JSON first because a credential is not guaranteed to be comma-free. A GCP
// service-account key is a JSON document, and splitting it on commas shreds it
// into a dozen meaningless entries — silently, since every fragment still
// parses as something. The comma form stays because it is what most properties
// are written as and it is far easier to type.
//
// This used to be two parsers: the catalog subcommand read JSON, while append
// and upsert only split on commas, so the same credential worked in one command
// and was mangled in another.
func parseProps(raw string) map[string]string {
	out := map[string]string{}
	add := func(k, v string) {
		// An empty key is a typo ("=value", a stray comma) or hostile input,
		// and a table property with no name is not parseable by anything
		// downstream. Skip it; the properties that matter are still applied.
		if k = strings.TrimSpace(k); k == "" {
			return
		}
		out[k] = strings.TrimSpace(v)
	}
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return out
	}
	if strings.HasPrefix(raw, "{") {
		var fromJSON map[string]string
		if err := json.Unmarshal([]byte(raw), &fromJSON); err == nil {
			for k, v := range fromJSON {
				add(k, v)
			}
			return out
		}
		// Fall through: a malformed JSON object is not a list of pairs either,
		// but the comma parser will simply find nothing, which reports itself
		// as a missing property rather than as a parse error.
	}
	for _, kv := range strings.Split(raw, ",") {
		if k, v, ok := strings.Cut(strings.TrimSpace(kv), "="); ok {
			add(k, v)
		}
	}
	return out
}

// ingestManifest is artio-load's own chain-closing record.
type ingestManifest struct {
	Tool string `json:"tool"`

	// Proxy is the outbound HTTP(S) proxy this run used (HTTPS_PROXY), with
	// any credentials replaced by REDACTED; null when it connected directly.
	// Through a proxy the address actually connected to is the proxy's
	// choice, so the record says one was there.
	Proxy *string `json:"proxy"`

	Mode string `json:"mode"`
	// PartitionColumn and PartitionValue say which partition a snapshot
	// load replaced.
	PartitionColumn string `json:"partition_column,omitempty"`
	PartitionValue  string `json:"partition_value,omitempty"`
	// CommitShape says how the replacement reached the table: "atomic" —
	// removal and addition in one snapshot — or "split", two commits, the
	// removal then the addition, for a catalog that takes only one snapshot
	// per update. A reader of the table's history will see one snapshot or
	// two, and the record of the load has to agree with what is there.
	CommitShape     string `json:"commit_shape,omitempty"`
	TableFormat     string `json:"table_format"`
	CatalogProvider string `json:"catalog_provider"`
	Table           string `json:"table"`
	CatalogURI      string `json:"catalog_uri"`
	// CatalogTLS is "skip-verify" when the load reached the catalog without
	// verifying its certificate, because the catalog's properties said
	// rest.tls.skip-verify=true.
	CatalogTLS  string `json:"catalog_tls,omitempty"`
	InputSHA256 string `json:"input_manifest_sha256"`

	// BatchKey names the window the input covers rather than the file that
	// described it, so a rerun that extracted the same window again is still
	// recognised as the same batch. Empty when the input has no watermark and
	// so no window to name — see inmanifest.BatchKey.
	BatchKey string `json:"batch_key,omitempty"`

	// BusinessDate is the day this batch is for, and it goes onto the snapshot
	// so a consumer can ask the table rather than the machine that ran the
	// load. DayComplete says the commit made that day whole here, which only a
	// snapshot load can claim.
	BusinessDate string `json:"business_date,omitempty"`
	DayComplete  bool   `json:"day_complete,omitempty"`

	// WatermarkColumn and WatermarkValue are how far the source had been read
	// when this batch was extracted, taken from the input manifest and put on
	// the commit so the next run can ask the table rather than a symlink on
	// one machine's disk.
	WatermarkColumn string `json:"watermark_column,omitempty"`
	WatermarkValue  string `json:"watermark_value,omitempty"`

	Files        []string `json:"files"`
	TableVersion *int64   `json:"table_version,omitempty"`

	// upsert statistics
	FilesScanned   int   `json:"files_scanned,omitempty"`
	FilesPruned    int   `json:"files_pruned,omitempty"`
	FilesRewritten int   `json:"files_rewritten,omitempty"`
	RowsDropped    int64 `json:"rows_dropped,omitempty"`
	RowsKept       int64 `json:"rows_kept,omitempty"`

	// Note says why a run committed nothing, when it committed nothing.
	Note string `json:"note,omitempty"`

	StartedAt   string `json:"started_at"`
	CompletedAt string `json:"completed_at"`
	SelfSHA256  string `json:"self_sha256"`
}

// nothingToIngest closes the chain for an input that carried no rows: an
// incremental extract whose window was empty. The ingest manifest is still
// written, saying so, because a step that ran and found nothing is a fact
// the run manifest records — a missing file would read as a step that
// never ran.
func nothingToIngest(m *inmanifest.Manifest, mode string, c *commonFlags) (bool, int) {
	if m.Output.Rows != 0 {
		return false, 0
	}
	im, err := newIngestManifest(mode, c, m)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return true, 1
	}
	im.Note = "the input manifest carries no rows; nothing was committed"
	if err := im.finalize(c.ingestManifest); err != nil {
		fmt.Fprintln(os.Stderr, "write ingest manifest:", err)
		return true, 1
	}
	fmt.Printf("artio-load: %s into %s: the input carries no rows; nothing to do\n", mode, c.table)
	return true, 0
}

// alreadyApplied reports a batch the table already holds, and writes the
// ingest manifest saying so.
//
// The manifest is the point. Exiting 0 without one looked reasonable — nothing
// was committed, so there was nothing to record — but artio-run reads that file
// to close the chain of custody, and a missing file is not "nothing happened",
// it is "the step never ran". So the guard that exists to make a retry safe
// made the retry fail: "ingest manifest missing". The qualification exercise
// found it on the most ordinary path there is, re-running a load whose batch
// the table already held.
//
// nothingToIngest has said the same thing about an empty window since it was
// written; this is that rule applied to the case it was not applied to.
func alreadyApplied(im *ingestManifest, h *ice.Handle, c *commonFlags) int {
	fmt.Printf("artio-load: batch already applied to %s (%s of %s is on a committed snapshot); nothing to do\n",
		c.table, im.matchedBy(h), c.inputManifest)
	im.Note = "the batch was already on a committed snapshot; nothing was committed by this run"
	if err := im.finalize(c.ingestManifest); err != nil {
		fmt.Fprintln(os.Stderr, "write ingest manifest:", err)
		return 1
	}

	return 0
}

func newIngestManifest(mode string, c *commonFlags, m *inmanifest.Manifest) (*ingestManifest, error) {
	inHash, err := hashFile(c.inputManifest)
	if err != nil {
		return nil, fmt.Errorf("hash input manifest: %w", err)
	}
	batchKey := m.BatchKey()
	if c.runChain {
		batchKey = m.RunBatchKey()
	}
	return &ingestManifest{
		Tool: "artio-load", Proxy: runProxy, Mode: mode, TableFormat: c.tableFormat,
		CatalogProvider: c.catalogProvider, Table: c.table, CatalogURI: c.catalogURI,
		CatalogTLS:  c.catalogTLS,
		InputSHA256: inHash, BatchKey: batchKey, BusinessDate: c.businessDate,
		WatermarkColumn: watermarkColumn(m), WatermarkValue: watermarkValue(m),
		StartedAt: time.Now().UTC().Format(time.RFC3339),
	}, nil
}

// batchProps names this batch on the snapshot it lands in. Both keys go on,
// because they answer different questions: the manifest digest catches a
// retried ingest step over the file still on disk, and the batch key catches a
// rerun that extracted the same window again. The guard matches on either.
func (im *ingestManifest) batchProps() map[string]string {
	p := map[string]string{ice.InputManifestProp: im.InputSHA256}
	if im.BatchKey != "" {
		p[ice.BatchKeyProp] = im.BatchKey
	}
	// What a consumer reads. The two keys above answer "has this been done";
	// these answer "how far has this catalog got", which is the question a
	// reader of a mirror has and could not previously ask of the table.
	if im.BusinessDate != "" {
		p[ice.BusinessDateProp] = im.BusinessDate
	}
	if im.DayComplete {
		p[ice.DayCompleteProp] = "true"
	}
	// And what the next run reads: where the source had got to when this
	// batch was taken.
	if im.WatermarkColumn != "" {
		p[ice.WatermarkColumnProp] = im.WatermarkColumn
		p[ice.WatermarkValueProp] = im.WatermarkValue
	}
	return p
}

// batchPropsAny is batchProps for the one call that takes any-valued props.
func (im *ingestManifest) batchPropsAny() map[string]any {
	p := make(map[string]any, 2)
	for k, v := range im.batchProps() {
		p[k] = v
	}
	return p
}

// alreadyApplied asks the table whether this batch is already in it, under
// either of the two names it could have been committed under.
func (im *ingestManifest) alreadyApplied(h *ice.Handle) bool {
	return h.BatchAlreadyApplied(im.InputSHA256) || h.BatchAlreadyApplied(im.BatchKey)
}

// matchedBy says which of the two keys the table recognised, so the operator
// reading "nothing to do" can tell a retried step (the manifest digest) from a
// rerun over a window already loaded (the batch key). They mean different
// things about what happened, and the message used to imply the first.
func (im *ingestManifest) matchedBy(h *ice.Handle) string {
	if h.BatchAlreadyApplied(im.InputSHA256) {
		return "the digest"
	}
	return "the batch key"
}

func (im *ingestManifest) finalize(path string) error {
	im.CompletedAt = time.Now().UTC().Format(time.RFC3339)
	im.SelfSHA256 = ""
	pre, err := json.MarshalIndent(im, "", "  ")
	if err != nil {
		return err
	}
	sum := sha256.Sum256(pre)
	im.SelfSHA256 = "sha256:" + hex.EncodeToString(sum[:])
	final, err := json.MarshalIndent(im, "", "  ")
	if err != nil {
		return err
	}
	// 0600: an ingest manifest carries row counts, watermarks and the batch
	// key. See artio-run/internal/runner/landing.go.
	return os.WriteFile(path, append(final, '\n'), 0o600)
}

func hashFile(path string) (string, error) {
	b, err := os.ReadFile(path) // #nosec G304 -- path is the -input-manifest flag (hashFile's only caller records its digest in the ingest manifest); read-only
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(b)
	return "sha256:" + hex.EncodeToString(sum[:]), nil
}

func randHex(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("random file name: %w", err)
	}
	return hex.EncodeToString(b), nil
}

// ── append ────────────────────────────────────────────────────────────

func runAppend(args []string) int { return runAppendLike("append", args) }

// runSnapshot is an append that owns one partition: the table is partitioned
// by -partition-column (created so if absent), and the run replaces the
// rows whose value is -partition-value before adding its own. A day's full
// snapshot, loaded twice, is one day's rows, not two.
func runSnapshot(args []string) int { return runAppendLike("snapshot", args) }

func runAppendLike(mode string, args []string) int {
	fs := flag.NewFlagSet(mode, flag.ExitOnError)
	c := addCommon(fs)
	objectPrefix := fs.String("object-prefix", "",
		"object prefix where the files were landed, or "+ice.TablePrefix+
			" to land them under the destination table's own location")
	partitionColumn := fs.String("partition-column", "", "snapshot: the column the table is partitioned by")
	partitionValue := fs.String("partition-value", "", "snapshot: this run's value of the partition column; its partition is replaced")
	if !parseFlags(fs, args) {
		return 2
	}
	if err := c.validate(); err != nil {
		fmt.Fprintln(os.Stderr, mode+":", err)
		return 2
	}
	if *objectPrefix == "" {
		fmt.Fprintln(os.Stderr, mode+" requires -object-prefix")
		return 2
	}
	snapshot := mode == "snapshot"
	if snapshot {
		// A snapshot load replaces the whole partition for its value, so after
		// this commit that day is finished in this table — which is the one
		// case the loader can say so from what it already knows. The partition
		// value is the day when the orchestrator did not name one separately,
		// because partitioning by the business date is what a daily snapshot
		// means.
		if c.businessDate == "" {
			c.businessDate = *partitionValue
		}
	}
	if snapshot && (*partitionColumn == "" || *partitionValue == "") {
		fmt.Fprintln(os.Stderr, "snapshot requires -partition-column and -partition-value")
		return 2
	}

	m, err := inmanifest.Load(c.inputManifest)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if done, code := nothingToIngest(m, mode, c); done {
		return code
	}
	// @table lands the files wherever the catalog says the table lives, which
	// is the only prefix a Unity Catalog managed table will accept: Unity
	// chooses the location, and its REST write path refuses files from
	// anywhere else. Resolving it needs the table open — and, when the
	// contract asked for the table to be created, created first, because the
	// catalog assigns the location at creation. So the layout of this batch
	// onto the prefix waits until the iceberg branch below has both.
	tableRelative := ice.IsTablePrefix(*objectPrefix)
	prefix := storedPrefix(*objectPrefix)

	// sources are where the extract wrote; paths are where the table will read.
	// They are the same location when the platform runs beside the warehouse,
	// and different when it does not — which is the whole point: the extract
	// runs on the source system and the destination is somewhere else.
	var sources []string
	for _, p := range m.DataFiles() {
		sources = append(sources, p.Path)
	}
	// layout maps this batch's parts onto a landed prefix. Written once and
	// called from two places rather than inlined, because the whole of @table
	// is that the same mapping happens against a prefix nobody knew yet.
	layout := func(prefix string) (paths, appendable, pushable []string) {
		for _, p := range m.DataFiles() {
			path := prefix + "/" + filepath.Base(p.Path)
			paths = append(paths, path)
			// An extract that found nothing still writes a Parquet file — header,
			// schema, no row groups. Iceberg refuses to reference one ("record
			// count must be greater than 0") and refuses the whole batch with it,
			// so a watermark run on a quiet source would fail the pipeline. That
			// is the ordinary case for incremental ingestion, not an error.
			if p.Rows > 0 {
				appendable = append(appendable, path)
				pushable = append(pushable, p.Path)
			}
		}
		return paths, appendable, pushable
	}
	// nonEmpty is the parts a commit can reference; see layout.
	nonEmpty := func(parts []inmanifest.Part) []inmanifest.Part {
		var out []inmanifest.Part
		for _, p := range parts {
			if p.Rows > 0 {
				out = append(out, p)
			}
		}
		return out
	}
	var paths, appendable, pushable []string
	if !tableRelative {
		paths, appendable, pushable = layout(prefix)
	}
	// Whichever copy is readable here is the one to check and to create the
	// table from: before a push the bytes exist only locally.
	localSources := readableLocally(sources)

	im, err := newIngestManifest(mode, c, m)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if snapshot {
		im.PartitionColumn, im.PartitionValue = *partitionColumn, *partitionValue
	}

	ctx := context.Background()
	switch c.tableFormat {
	case "iceberg":
		catalogType, props, err := c.icebergConfig()
		if err != nil {
			fmt.Fprintln(os.Stderr, "append:", err)
			return 2
		}
		// Create from whichever copy is readable: before a push the bytes are
		// only on this machine. Under @table there is no landed copy to read
		// instead — the location it would be at is the answer the table has
		// not been asked for yet — so the batch's own paths are used, which
		// the schema read resolves through the FileIO for their scheme
		// wherever they are.
		createFrom := paths
		switch {
		case tableRelative:
			createFrom = sources
		case len(localSources) == len(sources):
			createFrom = localSources
		}
		if err := ensureTablePartitioned(ctx, c, catalogType, props, createFrom, *partitionColumn); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		h, err := ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
		if err != nil {
			// Under @table a missing table is not just a failed load, it is
			// the reason nowhere could be found to put the files — worth
			// saying, because the operator gave no prefix to check.
			if tableRelative && ice.IsTableNotFound(err) {
				fmt.Fprintf(os.Stderr,
					"%s: -object-prefix %s lands the files where the catalog says %s lives, "+
						"and the catalog does not have that table.\n", mode, ice.TablePrefix, c.table)
				if c.createIfAbsent {
					fmt.Fprintf(os.Stderr,
						"  -create-if-absent was given and the table was still not there afterwards: "+
							"the batch carried no file to create it from.\n")
				} else {
					fmt.Fprintf(os.Stderr,
						"  Create it first, or set destination.create_if_absent (-create-if-absent) "+
							"so this run creates it and lands under the location the catalog assigns.\n")
				}
				return 1
			}
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if tableRelative {
			landed, lerr := ice.LandingPrefix(*objectPrefix, h)
			if lerr != nil {
				fmt.Fprintln(os.Stderr, mode+":", lerr)
				return 1
			}
			prefix = landed
			paths, appendable, pushable = layout(prefix)
			fmt.Printf("artio-load: -object-prefix %s resolved to %s\n", ice.TablePrefix, prefix)
		}
		if snapshot && !hasColumn(h.PartitionColumns(), *partitionColumn) {
			// A snapshot into an unpartitioned table would delete by a full
			// scan and rewrite, which is not what was asked for.
			fmt.Fprintf(os.Stderr, "snapshot: %s is partitioned by %v, not by %s; a snapshot load owns one partition of the column it names\n",
				c.table, h.PartitionColumns(), *partitionColumn)
			return 1
		}
		// A retried load must not double-append. The commit records which
		// input manifest it was built from; if this exact batch is already
		// in the table's history, the run is a replay of work already done.
		if im.alreadyApplied(h) {
			return alreadyApplied(im, h, c)
		}
		if len(createFrom) > 0 {
			if err := ice.CheckFileFieldIDs(createFrom[0], h.SchemaFields()); err != nil {
				fmt.Fprintln(os.Stderr, "schema check:", err)
				return 1
			}
		}
		if err := fileColumnsFollow(ctx, c, catalogType, props, createFrom, &h); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if err := ingest.CheckSchema(m.Schema.Fields, h.SchemaFields()); err != nil {
			added, eerr := evolveTable(ctx, c, catalogType, props, createFrom)
			if eerr != nil {
				fmt.Fprintln(os.Stderr, "evolve:", eerr)
				return 1
			}
			if len(added) == 0 {
				fmt.Fprintln(os.Stderr, "schema check:", err)
				fmt.Fprintln(os.Stderr,
					"  destination.schema_evolution: add would append them")
				return 1
			}
			fmt.Printf("artio-load: added to %s: %s\n", c.table, strings.Join(added, ", "))
			// Reopen: the handle carries the schema as it was before the change.
			h, err = ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
			if err := ingest.CheckSchema(m.Schema.Fields, h.SchemaFields()); err != nil {
				fmt.Fprintln(os.Stderr, "schema check after evolving:", err)
				return 1
			}
		}
		// Check before pushing, not after. A batch that fails its rules should
		// never leave the source system at all — that is most of the point of
		// running here rather than in the cloud.
		//
		// Each file is read from where it actually lives: held shards locally,
		// already-landed ones through the table's FileIO. One opener for the
		// whole batch could not express that mix.
		//
		// Under @table the files are checked at their source rather than at
		// the destination, because the destination is the table's own location
		// and nothing has been copied there yet. Same bytes, read a step
		// earlier — and the check still happens before the copy, which is the
		// property that matters: a batch that fails its rules must not leave
		// the source system.
		//
		// Where each file lands is settled first: a name already holding other
		// bytes moves this batch's file to a name of its own (landBatch), and
		// the commit, the check and the ingest manifest all name where it went.
		landings := landBatch(ctx, h, prefix, im.InputSHA256, nonEmpty(m.DataFiles()))
		appendable = appendable[:0]
		for _, l := range landings {
			appendable = append(appendable, l.path)
		}
		dqPaths, dqOpen := appendable, mixedOpener(ctx, h, readableLocally(pushable))
		if tableRelative {
			dqPaths, dqOpen = pushable, sourceOpener(ctx, props, readableLocally(pushable))
		} else {
			// A file still to be pushed is read where it is now, as the push
			// will read it; one already in place, where the table will.
			dqPaths = dqPaths[:0:0]
			toPush := map[string]bool{}
			for _, l := range landings {
				if l.push {
					dqPaths = append(dqPaths, l.src)
					toPush[l.src] = true
				} else {
					dqPaths = append(dqPaths, l.path)
				}
			}
			dqOpen = eitherOpener(toPush, sourceOpener(ctx, props, readableLocally(pushable)), dqOpen)
		}
		if c.verifyRows {
			var files []rowFile
			for _, l := range landings {
				if l.push || tableRelative {
					files = append(files, rowFile{l.src, sourceRows(ctx, props)})
				} else {
					files = append(files, rowFile{l.path, tableRows(ctx, h)})
				}
			}
			if err := checkRows(m.Output.Rows, files); err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
		}
		if err := checkDQ(c.dq, dqPaths, dqOpen); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		pushed, err := pushFiles(ctx, h, props, landings)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if pushed > 0 {
			fmt.Printf("artio-load: pushed %d file(s) to %s\n", pushed, prefix)
		}
		if snapshot {
			filter, err := h.PartitionEqual(*partitionColumn, *partitionValue)
			if err != nil {
				fmt.Fprintln(os.Stderr, "snapshot:", err)
				return 1
			}
			// One commit where the catalog allows it: the day's old rows leave
			// and its new files join, so a reader never sees the day empty or
			// doubled. Where it does not, the same work is two commits — the
			// removal then the addition — and the manifest records that it was.
			// The day is whole here once this lands: the partition it names
			// has been replaced entire. Only a snapshot can claim that; an
			// append may be one batch of several and the loader cannot know.
			im.DayComplete = true
			shape, err := h.MergeDelete(ctx, filter, appendable, im.batchProps())
			im.CommitShape = string(shape)
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
			if shape == ice.CommitSplit {
				fmt.Printf("artio-load: replaced partition %s=%s of %s in two commits "+
					"(this catalog takes one snapshot per update)\n",
					*partitionColumn, *partitionValue, c.table)
			} else {
				fmt.Printf("artio-load: replaced partition %s=%s of %s\n", *partitionColumn, *partitionValue, c.table)
			}
		} else if len(appendable) > 0 {
			if err := h.AppendFiles(ctx, appendable, im.batchProps()); err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
		}
		publishClassification(ctx, h, c.declaredProvider(), c.table, c.contractName, c.classification, props)
	case "delta":
		if snapshot {
			fmt.Fprintln(os.Stderr, "snapshot: partition replacement is implemented for iceberg tables only")
			return 2
		}
		if tableRelative {
			// A Delta table's location comes from delta.table-uri, not from an
			// Iceberg catalog, and guessing which is meant would land the files
			// somewhere plausible and wrong.
			fmt.Fprintf(os.Stderr,
				"%s: -object-prefix %s is resolved from an Iceberg table's catalog location; "+
					"give a literal prefix for a delta destination\n", mode, ice.TablePrefix)
			return 2
		}
		tableURI, err := c.deltaTableURI()
		if err != nil {
			fmt.Fprintln(os.Stderr, "append:", err)
			return 2
		}
		h, err := deltaadapter.Open(ctx, tableURI, c.props())
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		fields, err := h.SchemaFields()
		if err != nil {
			fmt.Fprintln(os.Stderr, "schema check:", err)
			return 1
		}
		fieldNames := make([]string, 0, len(fields))
		for _, field := range fields {
			fieldNames = append(fieldNames, field.Name)
		}
		if err := ingest.CheckSchemaNames(m.Schema.Fields, fieldNames); err != nil {
			fmt.Fprintln(os.Stderr, "schema check:", err)
			return 1
		}
		// The same checks as an Iceberg table gets, over the files where the
		// commit will name them: nothing is copied for a Delta destination.
		if c.verifyRows {
			var files []rowFile
			for _, p := range appendable {
				files = append(files, rowFile{p, sourceRows(ctx, c.props())})
			}
			if err := checkRows(m.Output.Rows, files); err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
		}
		if err := checkDQ(c.dq, appendable, sourceOpener(ctx, c.props(), readableLocally(appendable))); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if len(appendable) > 0 {
			version, err := h.Append(appendable, im.batchPropsAny())
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
			im.TableVersion = &version
		}
	}
	// Recorded after the branch, not before it: under @table the files' paths
	// were not known until the catalog was asked where the table lives, and a
	// manifest naming paths the run did not use is a broken chain of custody.
	im.Files = appendable
	if err := im.finalize(c.ingestManifest); err != nil {
		fmt.Fprintln(os.Stderr, "write ingest manifest:", err)
		return 1
	}
	if len(appendable) == 0 {
		fmt.Printf("artio-load: nothing to append to %s — %d file(s), no rows\nmanifest: %s\n",
			c.table, len(paths), c.ingestManifest)
		return 0
	}
	if skipped := len(paths) - len(appendable); skipped > 0 {
		fmt.Printf("artio-load: appended %d files to %s (%d empty file(s) skipped)\nmanifest: %s\n",
			len(appendable), c.table, skipped, c.ingestManifest)
		return 0
	}
	fmt.Printf("artio-load: appended %d files to %s\nmanifest: %s\n", len(appendable), c.table, c.ingestManifest)
	return 0
}

func hasColumn(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

// ── upsert ────────────────────────────────────────────────────────────

func runUpsert(args []string) int {
	fs := flag.NewFlagSet("upsert", flag.ExitOnError)
	c := addCommon(fs)
	keys := fs.String("key", "", "merge key column(s), comma-separated")
	// An upsert has always written into the table's own data location — it
	// rewrites the table's files, so there is nowhere else its output could
	// go. The flag is accepted so a contract that says @table for its
	// destination can say it in every load mode, and a literal prefix is
	// refused rather than quietly ignored.
	objectPrefix := fs.String("object-prefix", "",
		"only "+ice.TablePrefix+": an upsert writes into the table's own data location")
	if !parseFlags(fs, args) {
		return 2
	}
	if err := c.validate(); err != nil {
		fmt.Fprintln(os.Stderr, "upsert:", err)
		return 2
	}
	if p := strings.TrimSpace(*objectPrefix); p != "" && !ice.IsTablePrefix(p) {
		fmt.Fprintf(os.Stderr,
			"upsert: -object-prefix %q: an upsert rewrites the table's own files and writes "+
				"its output beside them, so only %s is accepted here\n", p, ice.TablePrefix)
		return 2
	}
	if *keys == "" {
		fmt.Fprintln(os.Stderr, "upsert requires -key")
		return 2
	}
	if c.tableFormat != "iceberg" {
		fmt.Fprintln(os.Stderr, "upsert: delta is append-only; apply SCD and merge semantics in the transform layer")
		return 2
	}
	keyCols := strings.Split(*keys, ",")
	for i := range keyCols {
		keyCols[i] = strings.TrimSpace(keyCols[i])
	}

	m, err := inmanifest.Load(c.inputManifest)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if done, code := nothingToIngest(m, "upsert", c); done {
		return code
	}
	if err := m.VerifyLocal(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	var batchLocal []string
	for _, p := range m.DataFiles() {
		batchLocal = append(batchLocal, p.Path)
	}

	ctx := context.Background()
	catalogType, props, err := c.icebergConfig()
	if err != nil {
		fmt.Fprintln(os.Stderr, "upsert:", err)
		return 2
	}
	// Upserting into a table that does not exist yet is the ordinary first run
	// of a merge pipeline, so it needs this as much as append does.
	if err := ensureTable(ctx, c, catalogType, props, batchLocal); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	h, err := ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	im, err := newIngestManifest("upsert", c, m)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	// Same guard as append: an upsert replayed after an ambiguous failure
	// would delete and re-insert rows it already superseded. The batch is
	// in the table's history; the run has nothing left to do.
	if im.alreadyApplied(h) {
		return alreadyApplied(im, h, c)
	}
	// Files this run writes into the table's data location exist before the
	// commit that makes them live. If the run dies in between they are
	// orphans: invisible to readers through the catalog, but present in
	// storage where add_files-style discovery can turn them into duplicate
	// rows. On the way out, if the commit has not happened, discard them.
	var written []string
	committed := false
	defer func() {
		if committed || len(written) == 0 {
			return
		}
		removed, failed, err := h.DiscardOrphans(ctx, written)
		for _, p := range removed {
			fmt.Fprintf(os.Stderr, "artio-load: discarded uncommitted %s\n", p)
		}
		if err != nil {
			fmt.Fprintf(os.Stderr,
				"warning: could not verify uncommitted files against the table (%v); "+
					"%d file(s) left under %s\n", err, len(written), h.DataLocation())
		} else if failed > 0 {
			fmt.Fprintf(os.Stderr,
				"warning: %d uncommitted file(s) could not be deleted\n", failed)
		}
	}()
	if len(batchLocal) > 0 {
		if err := ice.CheckFileFieldIDs(batchLocal[0], h.SchemaFields()); err != nil {
			fmt.Fprintln(os.Stderr, "schema check:", err)
			return 1
		}
	}
	if err := fileColumnsFollow(ctx, c, catalogType, props, batchLocal, &h); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	if err := ingest.CheckSchema(m.Schema.Fields, h.SchemaFields()); err != nil {
		added, eerr := evolveTable(ctx, c, catalogType, props, batchLocal)
		if eerr != nil {
			fmt.Fprintln(os.Stderr, "evolve:", eerr)
			return 1
		}
		if len(added) == 0 {
			fmt.Fprintln(os.Stderr, "schema check:", err)
			fmt.Fprintln(os.Stderr,
				"  destination.schema_evolution: add would append them")
			return 1
		}
		fmt.Printf("artio-load: added to %s: %s\n", c.table, strings.Join(added, ", "))
		h, err = ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if err := ingest.CheckSchema(m.Schema.Fields, h.SchemaFields()); err != nil {
			fmt.Fprintln(os.Stderr, "schema check after evolving:", err)
			return 1
		}
	}
	// The incoming batch is still on local disk here, unlike append's.
	if c.verifyRows {
		var files []rowFile
		for _, p := range batchLocal {
			files = append(files, rowFile{p, sourceRows(ctx, props)})
		}
		if err := checkRows(m.Output.Rows, files); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
	}
	if err := checkDQ(c.dq, batchLocal, dq.LocalOpener); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	ks, err := ingest.BuildKeySet(batchLocal, keyCols)
	if err != nil {
		fmt.Fprintln(os.Stderr, "key set:", err)
		return 1
	}

	files, err := h.PlanDataFiles(ctx)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	affected, pruned := ingest.Prune(files, ks)
	if pruned == 0 && len(affected) == len(files) && len(files) > 4 {
		fmt.Fprintf(os.Stderr, "warning: pruning eliminated 0 of %d files — "+
			"partition or sort the table by %s to avoid full rewrites\n",
			len(files), keyCols[0])
	}

	// Hand the batch's keys to Iceberg as a predicate when we can. It finds
	// the superseded rows itself, and — this is the point — it honours the
	// table's own write.delete.mode, so a table configured for merge-on-read
	// gets delete files instead of rewritten data. Rewriting here would make
	// that choice for the table's owner.
	//
	// Except when that choice is copy-on-write and we can already see the
	// rewrite is bigger than it needs to be. Measured on twelve shards with a
	// batch touching four of them, the predicate delete rewrites all twelve
	// while the pruned rewrite below touches four. Both produce copy-on-write
	// semantics and the same table; one reads three times the data.
	//
	// Timed against the previous build, same tables, best of repeated runs:
	//
	//	1.2M rows, 300k keys over 4 of 12 shards   1.80s -> 0.22s
	//	1.2M rows, 300k keys over all 12 shards    2.22s -> 2.26s
	//	 60k rows, 10.5k keys over 4 of 12 shards  0.13s -> 0.08s
	//
	// The gain grows with the data, which is what an I/O reduction should do,
	// and the case pruning cannot help is unchanged because it takes this same
	// predicate path. On object storage the difference should widen rather than
	// narrow: these numbers are a warm local filesystem.
	//
	// So the predicate keeps the decision only where it is actually making one:
	// on a merge-on-read table, where it would write delete files rather than
	// rewrite anything. On a copy-on-write table with files to prune, there is
	// nothing to defer to.
	mode, v2 := h.DeleteMode()
	if pruned > 0 && mode != "merge-on-read" {
		fmt.Fprintf(os.Stderr,
			"artio-load: pruning excludes %d of %d files; rewriting %d rather than "+
				"letting the predicate rewrite all %d\n",
			pruned, len(files), len(affected), len(files))
	} else if tryMerge(ctx, h, c, m, im, ks, batchLocal, keyCols, mode, v2) {
		return 0
	}

	im.FilesScanned, im.FilesPruned = len(files), pruned

	dataDir := h.DataLocation()
	var toDelete, toAdd []string

	// Rewrite affected files (drop superseded rows).
	for _, f := range affected {
		data, err := h.ReadFile(ctx, f.Path)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		out, kept, dropped, err := ingest.RewriteDrop(ctx, data, ks)
		if err != nil {
			fmt.Fprintf(os.Stderr, "rewrite %s: %v\n", f.Path, err)
			return 1
		}
		if dropped == 0 {
			continue // pruning false positive — leave the file alone
		}
		im.FilesRewritten++
		im.RowsDropped += dropped
		im.RowsKept += kept
		toDelete = append(toDelete, f.Path)
		if kept > 0 {
			suffix, err := randHex(12)
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
			np := fmt.Sprintf("%s/artio-load-rw-%s.parquet", dataDir, suffix)
			if err := h.WriteFile(ctx, np, out); err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 1
			}
			written = append(written, np)
			toAdd = append(toAdd, np)
		}
	}

	// Land the change batch itself as new data files.
	for _, lp := range batchLocal {
		data, err := os.ReadFile(lp) // #nosec G304 -- lp is a data file listed in the -input-manifest manifest, already re-hashed against its recorded SHA-256 by m.VerifyLocal() in runUpsert
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		suffix, err := randHex(12)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		np := fmt.Sprintf("%s/artio-load-in-%s.parquet", dataDir, suffix)
		if err := h.WriteFile(ctx, np, data); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		written = append(written, np)
		toAdd = append(toAdd, np)
	}
	im.Files = toAdd

	if err := h.ReplaceFiles(ctx, toDelete, toAdd, im.batchProps()); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	committed = true
	publishClassification(ctx, h, c.declaredProvider(), c.table, c.contractName, c.classification, props)
	if err := im.finalize(c.ingestManifest); err != nil {
		fmt.Fprintln(os.Stderr, "write ingest manifest:", err)
		return 1
	}
	fmt.Printf("artio-load: upsert into %s — %d scanned, %d pruned, %d rewritten, %d rows superseded\nmanifest: %s\n",
		c.table, im.FilesScanned, im.FilesPruned, im.FilesRewritten, im.RowsDropped, c.ingestManifest)
	return 0
}

// publishClassification writes the contract's classification onto the table.
//
// After the data, deliberately. A table whose properties say a column is PCI
// while the rows have not landed describes something that does not exist; the
// other order merely means the classification appears a moment later.
//
// Failure here does not fail the run. The rows are committed and correct, and
// unwinding them because a property write failed would trade a metadata gap for
// a data gap. It is reported loudly instead, and the next run retries it,
// because the properties are derived from the contract rather than accumulated.
func publishClassification(ctx context.Context, h *ice.Handle, provider, table, contractName, spec string, props map[string]string) {
	if strings.TrimSpace(spec) == "" {
		return
	}
	cols, err := catalogprofile.ParseColumns(spec)
	if err != nil {
		fmt.Fprintln(os.Stderr, "classification:", err)
		return
	}
	support := catalogprofile.Classification(provider)
	if !support.Properties {
		fmt.Fprintf(os.Stderr,
			"classification: catalog provider %q carries no classification metadata; "+
				"%d classified column(s) are recorded in the contract only\n",
			provider, len(cols))
		return
	}

	desired := catalogprofile.Properties(contractName, cols)
	current := h.Properties()
	if !catalogprofile.Changed(current, desired) {
		fmt.Printf("artio-load: classification unchanged for %d column(s)\n", len(cols))
		// Still reconciled: the properties agreeing says nothing about whether
		// the tags were ever written, and a run that skipped them because of a
		// transient failure would otherwise never retry.
		publishNativeTags(ctx, provider, support, table, contractName, cols, current, desired, props)
		return
	}

	write := map[string]string{}
	for key, value := range desired {
		write[key] = value
	}
	// Clear what the classification no longer covers, so a declassified column
	// does not leave the catalog asserting a label nobody holds any more.
	for key, value := range catalogprofile.Stale(current, desired) {
		write[key] = value
	}
	write[catalogprofile.UpdatedAtKey] = time.Now().UTC().Format(time.RFC3339)

	if _, err := h.SetProperties(ctx, write); err != nil {
		fmt.Fprintln(os.Stderr, "classification: not published:", err)
		return
	}
	fmt.Printf("artio-load: classification published for %d column(s)\n", len(cols))
	publishNativeTags(ctx, provider, support, table, contractName, cols, current, desired, props)
}

// publishNativeTags writes the classification where governance can bind to it.
//
// Table properties are portable and a person can read them, but a Unity column
// mask or row filter attaches to a column TAG — a policy written against a
// property matches nothing. A classification that stops at properties is
// visible to a reader and invisible to the thing meant to act on it.
//
// Failure does not fail the run, for the same reason the property write does
// not: the rows are committed and correct, and unwinding them because a tag
// write was refused would trade a metadata gap for a data gap. It is reported
// loudly, and the next run retries it, because the tags are derived from the
// contract rather than accumulated.
func publishNativeTags(
	ctx context.Context,
	provider string,
	support catalogprofile.ClassificationSupport,
	table, contractName string,
	cols []catalogprofile.Column,
	current, desired map[string]string,
	props map[string]string,
) {
	if !support.NativeColumnTags {
		return
	}
	switch strings.ToLower(strings.TrimSpace(provider)) {
	case "glue":
		publishGlueParameters(ctx, table, contractName, cols, current, desired, props)
		return
	case "unity":
	default:
		fmt.Fprintln(os.Stderr, "classification:", support.Note)
		return
	}

	cfg, configured, err := unity.ConfigFromEnv()
	if err != nil {
		fmt.Fprintln(os.Stderr, "classification: Unity tags not written:", err)
		return
	}
	if !configured {
		// The common case for anyone not using Unity's governance features.
		fmt.Fprintln(os.Stderr, "classification:", support.Note)
		// The variables the client actually reads. This used to name
		// ARTIO_UNITY_WAREHOUSE_ID, which nothing has ever read: the tag API
		// needs no SQL warehouse, and an operator following the message
		// provisioned one and still got no tags.
		fmt.Fprintln(os.Stderr,
			"classification: set ARTIO_UNITY_HOST and either ARTIO_UNITY_TOKEN, or "+
				"ARTIO_UNITY_CLIENT_ID and ARTIO_UNITY_CLIENT_SECRET for a service "+
				"principal, to write them.")
		return
	}

	tagged := make([]unity.Column, 0, len(cols))
	for _, c := range cols {
		tagged = append(tagged, unity.Column{
			Name: c.Name, Class: c.Class, Mode: c.Mode, Contract: contractName,
		})
	}

	// A column the contract has stopped classifying keeps its tag otherwise,
	// and a mask policy would go on applying to a column nobody classifies.
	var declassified []string
	for key := range catalogprofile.Stale(current, desired) {
		declassified = append(declassified, strings.TrimPrefix(key, catalogprofile.ColumnPrefix))
	}
	sort.Strings(declassified)

	client := unity.NewClient(cfg)
	n, err := client.SetColumnTags(ctx, table, tagged, declassified)
	if err != nil {
		// Reported after the count, so a partial success is visible rather
		// than looking like nothing happened.
		if n > 0 {
			fmt.Fprintf(os.Stderr, "classification: Unity tags written for %d of %d column(s) before failing\n", n, len(tagged))
		}
		fmt.Fprintln(os.Stderr, "classification: Unity tags not written:", err)
		return
	}
	fmt.Printf("artio-load: Unity column tags set on %d column(s)", n)
	if len(declassified) > 0 {
		fmt.Printf(", cleared on %d", len(declassified))
	}
	fmt.Println()
}

// publishGlueParameters writes the classification onto the Glue table's
// columns.
//
// Glue's per-column Parameters are genuine column-level metadata, unlike a
// table property which describes the table and leaves the reader to work out
// which column it meant.
//
// Credentials come from the default AWS chain — this runs where the S3 and
// DynamoDB paths already run, so requiring a second mechanism would be a
// gratuitous difference.
func publishGlueParameters(
	ctx context.Context,
	table, contractName string,
	cols []catalogprofile.Column,
	current, desired map[string]string,
	props map[string]string,
) {
	database, name, err := glue.SplitTable(table)
	if err != nil {
		fmt.Fprintln(os.Stderr, "classification: Glue parameters not written:", err)
		return
	}

	client, err := glue.NewClient(ctx, props["region"], props["glue.catalog-id"])
	if err != nil {
		fmt.Fprintln(os.Stderr, "classification: Glue parameters not written:", err)
		return
	}

	tagged := make([]glue.Column, 0, len(cols))
	for _, c := range cols {
		tagged = append(tagged, glue.Column{
			Name: c.Name, Class: c.Class, Mode: c.Mode, Contract: contractName,
		})
	}

	changed, sent, err := client.SetColumnParameters(ctx, database, name, tagged)
	if err != nil {
		fmt.Fprintln(os.Stderr, "classification: Glue parameters not written:", err)
		return
	}
	if !sent {
		fmt.Printf("artio-load: Glue column parameters unchanged for %d column(s)\n", len(tagged))
		return
	}
	fmt.Printf("artio-load: Glue column parameters set on %d column(s)\n", changed)
	if client.LastTableWasIceberg() {
		// Said every run, because it is true every run. Iceberg rebuilds the
		// Glue column list on each commit and overwrites column parameters
		// wholesale, so what was just written is correct now and gone after
		// the next commit by anything other than this pipeline.
		fmt.Fprintln(os.Stderr,
			"classification: this is an Iceberg table — Glue rebuilds its column "+
				"parameters on every commit, so these are re-applied each ingest and "+
				"erased by any other writer in between. Lake Formation LF-Tags are the "+
				"durable mechanism on AWS and are not written here.")
	}
}

// tryMerge attempts the predicate-based merge and reports whether it handled
// the load.
//
// It declines rather than fails in three cases, each of which the rewrite path
// still covers: a composite key too large to express as a disjunction, a
// key column whose type it cannot turn into a literal, and a v1 table asking
// for merge-on-read it cannot have. Declining keeps the older path as the
// answer for everything this one cannot do, which matters because this one
// changes how a table's files are physically organised.
func tryMerge(ctx context.Context, h *ice.Handle, c *commonFlags, m *inmanifest.Manifest,
	im *ingestManifest, ks *ingest.KeySet, batchLocal, keyCols []string,
	mode string, mergeOnReadAvailable bool) bool {
	if mode == "merge-on-read" && !mergeOnReadAvailable {
		fmt.Fprintln(os.Stderr,
			"warning: table asks for merge-on-read but is format v1, where Iceberg "+
				"supports copy-on-write only; rewriting instead")
	}
	if h.MergeOnReadUnsafe() {
		// Declining loudly. A merge-on-read delete over files added by add_files
		// commits nothing and reports success, so the batch would be appended on
		// top of the rows it was meant to supersede.
		//
		// Re-tested against iceberg-go main on 2026-08-13 — 493 commits past
		// v0.6.0, with the deletion-vector work and a RoaringBitmap dependency
		// in place. Unchanged: a v2 table set to merge-on-read, five rows, a
		// batch superseding two, produced seven rows, both values of every
		// superseded key, and total-delete-files: 0. The same fixture on a
		// copy-on-write table gave the correct five, so it is the merge-on-read
		// write path over add_files, not the fixture. The README lists "Write
		// Pos Delete" as supported, which is why this is worth writing down: the
		// failure is silent, and the documentation does not predict it.
		//
		// PyIceberg takes the same position — it recognises merge-on-read,
		// warns, and rewrites instead.
		fmt.Fprintln(os.Stderr,
			"warning: this table sets write.delete.mode=merge-on-read, but a "+
				"merge-on-read delete over files added by add_files removes no rows "+
				"and still reports success (iceberg-go v0.6.0). Falling back to a "+
				"copy-on-write rewrite so the merge is correct.")
		return false
	}

	// Which key columns are integers, so the predicate carries typed literals.
	// Comparing an int64 column against the string "42" matches nothing, and it
	// does so silently — a merge that deleted no rows and reported success.
	intCols := map[string]bool{}
	for _, f := range h.SchemaFields() {
		t := strings.ToLower(f.Type)
		if strings.Contains(t, "int") || t == "long" {
			intCols[f.Name] = true
		}
	}

	filter, err := ingest.DeleteExpression(ks, intCols)
	if err != nil {
		fmt.Fprintf(os.Stderr,
			"note: merging by predicate not used (%v); rewriting files instead\n", err)
		return false
	}

	uploaded, err := uploadBatch(ctx, h, batchLocal)
	if err != nil {
		fmt.Fprintln(os.Stderr, "upload batch:", err)
		return false
	}

	shape, err := h.MergeDelete(ctx, filter, uploaded, im.batchProps())
	if err != nil {
		fmt.Fprintln(os.Stderr, "merge:", err)
		// The new rows are not in the table, and the batch files were already
		// copied into the table location; the caller falls back to a rewrite
		// that uploads fresh copies under new names. Discard what is not
		// referenced rather than leave duplicates for discovery tooling to
		// turn into rows.
		//
		// On a split merge the removal may already have landed — the fallback
		// still converges, because the rewrite finds no file holding the
		// superseded keys and simply appends the batch.
		if removed, failed, derr := h.DiscardOrphans(ctx, uploaded); derr == nil {
			for _, p := range removed {
				fmt.Fprintf(os.Stderr, "artio-load: discarded uncommitted %s\n", p)
			}
			if failed > 0 {
				fmt.Fprintf(os.Stderr,
					"warning: %d uncommitted file(s) could not be deleted\n", failed)
			}
		} else {
			fmt.Fprintf(os.Stderr,
				"warning: could not verify uncommitted files against the table (%v)\n", derr)
		}
		return false
	}

	publishClassification(ctx, h, c.declaredProvider(), c.table, c.contractName,
		c.classification, nil)

	im.Mode = "upsert"
	im.Files = uploaded
	im.CommitShape = string(shape)
	if err := im.finalize(c.ingestManifest); err != nil {
		fmt.Fprintln(os.Stderr, "write ingest manifest:", err)
		return false
	}
	fmt.Printf("artio-load: merged into %s by predicate (%s) — %d key(s), %d file(s) added\n",
		c.table, mode, len(ks.Keys), len(uploaded))
	fmt.Printf("manifest: %s\n", c.ingestManifest)
	return true
}

// uploadBatch copies the incoming files into the table's data location and
// returns their new paths.
func uploadBatch(ctx context.Context, h *ice.Handle, batchLocal []string) ([]string, error) {
	dataDir := h.DataLocation()
	out := make([]string, 0, len(batchLocal))
	for _, lp := range batchLocal {
		f, err := os.Open(lp) // #nosec G304 -- lp is from batchLocal, which runUpsert passes through tryMerge: the -input-manifest data files m.VerifyLocal() re-hashed before any upload
		if err != nil {
			return nil, err
		}
		suffix, err := randHex(12)
		if err != nil {
			_ = f.Close()
			return nil, err
		}
		np := fmt.Sprintf("%s/artio-load-in-%s.parquet", dataDir, suffix)
		// Streamed for the same reason pushFiles is: reading the file in first
		// costs as much memory as the file is large, on a host that was sized
		// for a database rather than for a copy of one of its tables.
		_, err = h.WriteFrom(ctx, np, f)
		_ = f.Close()
		if err != nil {
			return nil, err
		}
		out = append(out, np)
	}
	return out, nil
}

// ensureTable creates the destination when the contract asked for it and the
// catalog does not have it.
//
// Nothing in this platform created tables before, so a pipeline promoted to a
// new environment stopped on its first run until someone provisioned the table
// by hand — and a table provisioned by hand is a second opinion about the
// schema, which is how the contract and the run came to disagree three times.
// Creating it from the file that is about to be written removes both problems.
// evolveTable brings the destination up to the written file when the contract
// allows it, and reports the columns it added.
//
// Reached only after a schema check has already failed, so the file has
// columns the table does not. Whether that is a failure or a change to follow
// is the contract's decision rather than this code's, which is why the default
// refuses and names the setting that would permit it.
func evolveTable(ctx context.Context, c *commonFlags, catalogType string,
	props map[string]string, paths []string) ([]string, error) {
	mode, err := ice.ParseEvolveMode(c.schemaEvolution)
	if err != nil {
		return nil, err
	}
	if mode == ice.EvolveNone {
		return nil, nil
	}
	if len(paths) == 0 {
		return nil, fmt.Errorf("nothing to read the new columns' types from")
	}
	cat, err := ice.OpenCatalog(ctx, catalogType, c.catalogURI, props)
	if err != nil {
		return nil, err
	}
	return ice.AddMissingColumns(ctx, cat, props, c.table, paths[0], mode)
}

// fileColumnsFollow evolves the table for columns the written file carries
// and the table lacks — the contract's added columns, which the manifest's
// source fields do not list — under the contract's schema_evolution, and
// reopens the handle on the evolved table. A column the table lacks with
// evolution off is refused here, before the upload, with the setting named.
func fileColumnsFollow(ctx context.Context, c *commonFlags, catalogType string,
	props map[string]string, paths []string, h **ice.Handle) error {
	if len(paths) == 0 {
		return nil
	}
	missing, err := ice.FileColumnsMissingFrom(paths[0], (*h).SchemaFields())
	if err != nil {
		return fmt.Errorf("schema check: %w", err)
	}
	if len(missing) == 0 {
		return nil
	}
	added, err := evolveTable(ctx, c, catalogType, props, paths)
	if err != nil {
		return fmt.Errorf("evolve: %w", err)
	}
	if len(added) == 0 {
		return fmt.Errorf("schema check: the file carries columns the table lacks (%s); "+
			"destination.schema_evolution: add would append them", strings.Join(missing, ", "))
	}
	fmt.Printf("artio-load: added to %s: %s\n", c.table, strings.Join(added, ", "))
	nh, err := ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
	if err != nil {
		return err
	}
	*h = nh
	return nil
}

func ensureTable(ctx context.Context, c *commonFlags, catalogType string,
	props map[string]string, paths []string) error {
	return ensureTablePartitioned(ctx, c, catalogType, props, paths, "")
}

// ensureTablePartitioned is ensureTable with an identity partition on
// partitionColumn when the table has to be created; an existing table is
// left as it is and checked by the caller.
func ensureTablePartitioned(ctx context.Context, c *commonFlags, catalogType string,
	props map[string]string, paths []string, partitionColumn string) error {
	if !c.createIfAbsent || len(paths) == 0 {
		return nil
	}
	cat, err := ice.OpenCatalog(ctx, catalogType, c.catalogURI, props)
	if err != nil {
		return err
	}
	_, exists, err := ice.TableSchema(ctx, cat, c.table)
	if err != nil {
		return err
	}
	if exists {
		return nil
	}
	if partitionColumn != "" {
		if err := ice.CreateFromParquetPartitioned(ctx, cat, props, c.table, paths[0], partitionColumn); err != nil {
			return err
		}
		fmt.Fprintf(os.Stderr, "artio-load: created %s from the written schema, partitioned by %s\n", c.table, partitionColumn)
		return nil
	}
	if err := ice.CreateFromParquet(ctx, cat, props, c.table, paths[0]); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "artio-load: created %s from the written schema\n", c.table)
	return nil
}

// watermarkColumn and watermarkValue read the input manifest's watermark, which
// is absent for a full load and present for an incremental one.
func watermarkColumn(m *inmanifest.Manifest) string {
	if m == nil || m.Watermark == nil {
		return ""
	}

	return m.Watermark.Column
}

func watermarkValue(m *inmanifest.Manifest) string {
	if m == nil || m.Watermark == nil {
		return ""
	}

	return m.Watermark.Value
}

// ── watermark ─────────────────────────────────────────────────────────

// runWatermark prints how far the source had been read when this table was
// last loaded, as the table itself records it.
//
// It exists because the answer has to come from the destination and the
// orchestrator does not open catalogs — artio-run builds argv for this binary
// and that is the whole of their relationship. Rather than teach it Iceberg,
// it asks the tool that already speaks it.
//
// Two lines on stdout, column then value, so a value containing anything at
// all — a JSON array of Kafka offsets, a timestamp with spaces — needs no
// quoting or escaping. Nothing on stdout means the table has no watermark:
// either the contract is not incremental, or nothing has been loaded yet.
// That is not an error, and exiting non-zero for it would make a first run
// look like a failure.
//
// One line, "absent", means there is no table at all. That is a different
// answer from a table with no watermark, and the caller needs it: a table
// loaded by a release that recorded no watermark is continued from the local
// run history, but a table that is not there — never created, or dropped —
// holds nothing, and continuing from history would load only the rows past
// a watermark of data that is gone. A caller that predates this reads one
// line as no watermark, as before.
func runWatermark(args []string) int {
	fs := flag.NewFlagSet("watermark", flag.ExitOnError)
	c := addCommon(fs)
	if !parseFlags(fs, args) {
		return 2
	}
	if err := c.applySecretMode(); err != nil {
		fmt.Fprintln(os.Stderr, "watermark:", err)
		return 2
	}
	// artio-run hands the destination's properties over in the environment,
	// as it does for a load; until now this subcommand never read them.
	if c.catalogProps == "" {
		props, err := catalogPropsFromEnv()
		if err != nil {
			fmt.Fprintln(os.Stderr, "watermark:", err)
			return 2
		}
		c.catalogProps = props
	}
	if c.table == "" || c.catalogURI == "" && c.catalogProps == "" {
		fmt.Fprintln(os.Stderr, "watermark: -table and the catalog flags are required")
		return 2
	}
	ctx := context.Background()
	catalogType, props, err := c.icebergConfig()
	if err != nil {
		fmt.Fprintln(os.Stderr, "watermark:", err)
		return 1
	}
	h, err := ice.Open(ctx, catalogType, c.catalogURI, c.table, props)
	if err != nil {
		// A table that is not there yet has no watermark, which is the same
		// answer as a table that has one and has never been loaded: nothing.
		// The next run reads from the beginning either way.
		if errors.Is(err, catalog.ErrNoSuchTable) {
			fmt.Println("absent")
			return 0
		}

		// Anything else is a question that could not be put, and saying
		// "no watermark" would answer it anyway. That mattered more than it
		// looks: the caller reads an empty answer as "this destination has
		// not been loaded yet", so an unreachable catalog looked exactly like
		// a fresh one. In the qualification exercise, stopping the mirror made
		// the run refuse with "the destinations are not at the same watermark
		// and replaying the last batch did not put that right" — a data
		// problem, reported for a container that was switched off.
		fmt.Fprintln(os.Stderr, "watermark:", err)

		return 1
	}
	column, value := ice.LatestWatermark(h.Tbl)
	if column == "" {
		return 0
	}
	fmt.Println(column)
	fmt.Println(value)

	return 0
}

// parseFlags parses a subcommand that takes flags and nothing else. Go's flag
// package stops at the first argument that is not a flag and drops the flags
// after it, so such an argument is refused by name: `-create-if-absent false` would
// otherwise turn the flag on and lose the rest of the line.
func parseFlags(fs *flag.FlagSet, args []string) bool {
	if err := fs.Parse(args); err != nil {
		return false
	}
	if fs.NArg() > 0 {
		fmt.Fprintf(os.Stderr, "%s: unexpected argument %q\n", fs.Name(), fs.Arg(0))
		return false
	}
	return true
}
