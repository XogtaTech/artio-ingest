package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	connect "github.com/xogtatech/artio-connect"
	"github.com/xogtatech/artio-connect/connectv2"
	"github.com/xogtatech/artio-connect/process"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/fileextract"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// runConnect reads a source through a connector written against the
// published contract (github.com/xogtatech/artio-connect), as the sql, files
// and kafka paths read theirs, and lands it the same way: through the
// tokenize and validate stages, into Parquet, with a manifest.
//
// The connectors are compiled in (connectors.go) or installed beside a
// released build as executables in the connectors directory
// (ARTIO_CONNECTORS_DIR, by default ~/.artio/connectors), which artio-connect's
// process package runs; -kinds lists both. A
// connector's values are all text, and are landed as text, as a file's are:
// the contract says what they mean.
//
// The credential arrives as PARQ_DSN_FILE, resolved by artio-run from the
// contract's dsn_ref, as the sql path's DSN does, and never on the command
// line; the plain PARQ_DSN is refused unless the operator opted in to
// environment secrets (see dsn.go). The connector asks for it only if it
// needs one.
func runConnect(args []string) int {
	fs := flag.NewFlagSet("connect", flag.ExitOnError)
	kind := fs.String("kind", "", "the connector, as registered (see -kinds)")
	location := fs.String("location", "", "what to read, in the connector's terms: a table, SCHEMA.TABLE, a path")
	query := fs.String("query", "", "a query to run instead of reading -location whole (the connector's options.query)")
	optionsJSON := fs.String("options", "", "the connector's options as a JSON object of strings (contract source.options)")
	out := fs.String("out", "", "output Parquet path")
	label := fs.String("table", "", "table label for the manifest")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	resolveChain := addChainFlags(fs)
	manifestPath := fs.String("manifest", "", "manifest output path (default: <out>.manifest.json)")
	kinds := fs.Bool("kinds", false, "print the connectors this build has as JSON and exit")
	schemaOnly := fs.Bool("schema-only", false, "print the schema as JSON and exit")
	sample := fs.Int("sample", 0, "print up to N rows and the schema as JSON and exit")
	listTables := fs.Bool("list-tables", false, "print the tables the source holds as JSON and exit")
	describeKeys := fs.Bool("describe-keys", false, "print each table's key and NOT NULL columns as JSON and exit")
	schema := fs.String("schema", "", "with -describe-keys: the schema to describe; with -list-tables: list only this schema")
	keyTables := fs.String("tables", "", "with -describe-keys: only these tables of -schema, comma separated")
	renameSpec := fs.String("rename", "", "column aliases as src=dst[,src=dst...]")
	dropSpec := fs.String("drop", "", "columns to leave out, comma separated")
	addSpec := fs.String("add", "", "constant columns as name:type=value[,...] (contract schema.added): the business day a snapshot is read for, stamped on every row")
	shardBytes := fs.Int64("shard-bytes", 0, "roll to a new output file at about this many bytes (default 128MB)")
	batchRows := fs.Int("batch-rows", 0, "rows per record batch (0 uses the default)")
	_ = fs.Int("decode-workers", 0, "accepted for the runner's sake; a connector has no decode stage")
	contractFlag := fs.String("contract", "v1", "the connector contract to read through: v1, or v2 (stable since Artio Ingest v1.8.0: typed batches, "+
		"projection, filter pushdown, splits read ahead; falls back to v1 for a connector without a v2 side)")
	wmCol := fs.String("watermark-column", "", "with -contract=v2: a never-NULL column whose largest value read is recorded in the manifest")
	since := fs.String("since-manifest", "", "with -contract=v2: previous manifest whose recorded watermark becomes this run's lower bound (exclusive)")
	sinceColumn := fs.String("since-watermark-column", "", "with -contract=v2: watermark column of the lower bound, when not taking it from a manifest")
	sinceValue := fs.String("since-watermark-value", "", "with -contract=v2: watermark value of the lower bound (exclusive)")
	consistencyFlag := fs.String("consistency", "", "snapshot: require one point-in-time view of the source across every "+
		"split (-contract=v2, a connector that declares snapshot reads), refused before reading otherwise; "+
		"best_effort or empty: require nothing. The manifest records what the read gave")
	dqSpec := addDQFlag(fs)
	tokSpec := addTokenizeFlag(fs)
	tokWorkers := addTokenizeWorkersFlag(fs)
	vaultConc := addVaultConcurrencyFlag(fs)
	keyringConc := addKeyringConcurrencyFlag(fs)
	vaultWindow := addVaultWindowFlag(fs)
	applyPipelineFlags := addPipelineFlags(fs)
	if !parseFlags(fs, args) {
		return 2
	}
	link, err := resolveChain()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	applyPipelineFlags()

	// The installed connectors first, so that everything below — the
	// reserved-kind check included — sees them as it sees the compiled-in
	// ones. A broken executable, or one claiming a kind this build already
	// has, fails every connect command rather than only the reads that name
	// it: a platform that half-loaded its connectors would answer -kinds
	// with a list that is wrong.
	external, err := loadExternalConnectors()
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 2
	}
	// A connector may not take a built-in source kind: a contract naming
	// "sql" means the sql path, and a connector registered as sql would be
	// unreachable at best and read instead of it at worst. Refused before
	// anything else, so a build with one fails on its first use.
	if err := reservedKinds(connect.Registered()); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if *kinds {
		return printKinds(external)
	}

	// The credential is checked now, before a connector runs: a plain
	// PARQ_DSN that is not allowed, or a PARQ_DSN_FILE that is not
	// owner-only, is the operator's to fix and says so here, rather than
	// surfacing as whatever the connector makes of a failed callback.
	if _, err := dsnSecret(); err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 2
	}
	if *kind == "" {
		fmt.Fprintln(os.Stderr, "connect requires -kind (artio-extract connect -kinds lists them)")
		return 2
	}
	reg, err := connect.Lookup(*kind)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	version, err := parseContract(*contractFlag)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 2
	}
	wantsWatermark := *wmCol != "" || *since != "" || *sinceColumn != ""
	if version == contractV2 && !connectv2.Native(*kind) {
		// A connector with no v2 side of its own would be read through
		// connectv2.FromV1, every column text: the v1 path reads it the same,
		// so that is the path taken.
		fmt.Fprintf(os.Stderr, "connect: %s has no contract v2 side; reading it through v1\n", *kind)
		version = contractV1
	}
	consistency, err := parseConsistency(*consistencyFlag)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 2
	}
	if err := requireSnapshotPath(consistency, version, *kind); err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 2
	}
	if wantsWatermark && version != contractV2 {
		fmt.Fprintf(os.Stderr, "connect: an incremental read (-watermark-column, -since-*) needs -contract=v2 "+
			"and a connector with a v2 side; %s is read through v1, whole\n", *kind)
		return 2
	}
	options := map[string]string{}
	if strings.TrimSpace(*optionsJSON) != "" {
		if err := json.Unmarshal([]byte(*optionsJSON), &options); err != nil {
			fmt.Fprintf(os.Stderr, "connect: -options is not a JSON object of strings: %v\n", err)
			return 2
		}
	}
	if *query != "" {
		options["query"] = *query
	}
	cfg := connect.Config{Kind: *kind, Location: *location, Options: options, Credential: credentialFromEnv}
	// The context a source is opened with lives until it is closed: the
	// contract makes it the source's lifetime, not a bound on opening, so no
	// timeout is put on it here. A signal cancels it, which is how a read is
	// stopped — the connector returns an error from Next and the run fails
	// rather than landing a truncated table as whole.
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch {
	case *listTables:
		return connectListTables(ctx, reg, cfg, *schema)
	case *describeKeys:
		return connectDescribeKeys(ctx, reg, cfg, connect.KeysRequest{Schema: *schema, Tables: parseList(*keyTables)})
	case *schemaOnly || *sample > 0:
		return connectSample(ctx, reg, cfg, *sample)
	}

	if *location == "" && options["query"] == "" {
		fmt.Fprintln(os.Stderr, "connect requires -location or -query")
		return 2
	}
	if *out == "" {
		fmt.Fprintln(os.Stderr, "connect requires -out")
		return 2
	}
	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}
	if *label == "" {
		*label = *kind + ":" + *location
	}

	stage, err := buildStage(*tokSpec, *label, *tokWorkers,
		vaultBudget(*vaultConc, transformWorkers()),
		keyringBudget(*keyringConc, transformWorkers()), *vaultWindow)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tokenize: %v\n", err)
		return 2
	}
	validate, err := buildValidate(*dqSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dq: %v\n", err)
		return 2
	}
	stages := assembleStages(validate, stage)
	renames, err := parseRenames(*renameSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "rename: %v\n", err)
		return 2
	}

	// The added columns ride on the reader, as they do for a table: in the
	// file and the table, not in the manifest's source fields.
	added, err := parseAdded(*addSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "connect: -add: %v\n", err)
		return 2
	}
	var wrap func(pipeline.Reader) (pipeline.Reader, error)
	if len(added) > 0 {
		cols := make([]sqlextract.AddedColumn, len(added))
		for i, a := range added {
			cols[i] = sqlextract.AddedColumn{Name: a.Name, Type: a.Type, Value: a.Value}
		}
		wrap = func(r pipeline.Reader) (pipeline.Reader, error) { return sqlextract.WrapAdded(r, cols) }
	}

	var src fileextract.RowSource
	var v2 *v2Rows
	if version == contractV2 {
		req, err := v2RequestFrom(parseList(*dropSpec), *wmCol, *since, *sinceColumn, *sinceValue)
		if err != nil {
			fmt.Fprintln(os.Stderr, "connect:", err)
			return 2
		}
		req.Readers = transformWorkers()
		req.Consistency = consistency
		reg2, err := connectv2.Lookup(*kind)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
		if v2, err = openV2(ctx, reg2, cfg, req); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		fmt.Fprintf(os.Stderr, "connect: %s through contract v2: %s\n", *kind, v2.Negotiated)
		src = v2
	} else {
		v1src, err := reg.Open(ctx, cfg)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		src = v1src
	}
	res, err := fileextract.ConvertRows(src, *out, *shardBytes, stages, *batchRows, wrap)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		return 1
	}

	m := manifest.New("connect", *label)
	m.Description = *description
	m.Source.Driver = *kind
	m.Source.Query = describeRead(cfg)
	recordConsistency(m, v2)
	box, installed := connectorSandbox(*kind)
	recordSandbox(m, box, installed)
	if v2 != nil {
		// What bounded the read, as the sql path records its WHERE.
		if f := v2.read.Request.Filter; len(f) > 0 {
			m.Source.Query += " WHERE " + describeFilter(f)
		}
		wm, err := v2.watermark()
		if err != nil {
			fmt.Fprintln(os.Stderr, "connect: watermark:", err)
			return 1
		}
		m.Watermark = wm
	}
	if h := options["host"]; h != "" {
		m.Source.Host = h
	}
	fields := fieldsFor(res.Columns)
	dropped := parseList(*dropSpec)
	for i := range fields {
		if target, ok := renames[fields[i].Name]; ok {
			fields[i].Target = target
		}
		for _, d := range dropped {
			if d == fields[i].Name {
				fields[i].Skip = true
			}
		}
	}
	m.Schema.Fields = fields
	m.Schema.Fingerprint = manifest.Fingerprint(fields)
	size, digest := recordShards(m, res.Shards, *out, "")
	m.Output.Bytes, m.Output.SHA256, m.Output.Rows = size, digest, int(res.Rows)
	dqFailed := recordDQ(m, validate)
	recordTokenization(m, stage)
	if err := m.Finalize(*manifestPath, link); err != nil {
		fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
		return 1
	}
	fmt.Printf("artio-extract: %s %d rows -> %s (%d bytes)\nmanifest: %s\n", *kind, res.Rows, *out, size, *manifestPath)
	if dqFailed {
		fmt.Fprintln(os.Stderr, "artio-extract: data quality rules failed; nothing was handed on")
		return 1
	}
	return 0
}

// credentialFromEnv hands a connector the credential artio-run resolved,
// only when the connector asks for it: PARQ_DSN read through secretenv.
func credentialFromEnv(context.Context) (string, error) {
	v, err := dsnSecret()
	if err != nil {
		return "", err
	}
	if v != "" {
		return v, nil
	}
	return "", connect.ErrNoCredential
}

// builtinKinds are the source kinds artio-extract reads itself, which a
// connector may not register as. artio-run's contract keeps the same list.
var builtinKinds = []string{"sql", "unload", "files", "kafka"}

func reservedKinds(regs []connect.Registration) error {
	for _, r := range regs {
		for _, b := range builtinKinds {
			if r.Kind == b {
				return fmt.Errorf("connect: a connector is registered as %q, which is a built-in "+
					"source kind; rename the connector (the built-ins are %s)", r.Kind, strings.Join(builtinKinds, ", "))
			}
		}
	}
	return nil
}

// describeRead is what the manifest records as having been read: the query,
// or the location as a SELECT would name it. Never an option value, which
// could be anything a connector accepts.
func describeRead(cfg connect.Config) string {
	if q := strings.TrimSpace(cfg.Options["query"]); q != "" {
		return q
	}
	return cfg.Location
}

// connectorsDir is where installed connector executables live.
func connectorsDir() (dir string, explicit bool) {
	if d := os.Getenv("ARTIO_CONNECTORS_DIR"); d != "" {
		return d, true
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", false
	}
	return filepath.Join(home, ".artio", "connectors"), false
}

// loadExternalConnectors registers the executables in the connectors
// directory and returns each one's path by kind. The default directory not
// existing means none are installed; one named explicitly that does not
// exist is a mistake worth saying so about.
func loadExternalConnectors() (map[string]string, error) {
	dir, explicit := connectorsDir()
	externalMu.Lock()
	defer externalMu.Unlock()
	// A process registers a directory once: a kind cannot be registered
	// twice, and the tests run connect many times in one process.
	if r, ok := externalLoaded[dir]; ok {
		return r.paths, r.err
	}
	paths, boxes, err := registerExternal(dir, explicit)
	externalLoaded[dir] = externalResult{paths, boxes, err}
	return paths, err
}

type externalResult struct {
	paths map[string]string
	// boxes is each installed kind's sandbox, as artio-connect decided it
	// when it loaded the executable.
	boxes map[string]process.SandboxReport
	err   error
}

// connectorSandbox is the sandbox the installed connector of kind runs in,
// and false for a kind that is not an installed executable (compiled in).
func connectorSandbox(kind string) (process.SandboxReport, bool) {
	dir, _ := connectorsDir()
	externalMu.Lock()
	defer externalMu.Unlock()
	r, ok := externalLoaded[dir]
	if !ok {
		return process.SandboxReport{}, false
	}
	box, ok := r.boxes[kind]
	return box, ok
}

// recordSandbox puts the sandbox an installed connector ran in into the
// manifest, beside the transport it reported. A compiled-in connector runs
// in this process: nothing is recorded for it.
func recordSandbox(m *manifest.Manifest, box process.SandboxReport, installed bool) {
	if !installed {
		return
	}
	m.Source.Sandbox = &manifest.ConnectorSandbox{Mode: box.Mode, OS: box.OS, LandlockABI: box.LandlockABI,
		Seccomp: box.Seccomp, NotEnforced: box.NotEnforced, Substituted: box.Substituted, Note: box.Note}
}

var (
	externalMu     sync.Mutex
	externalLoaded = map[string]externalResult{}
)

func registerExternal(dir string, explicit bool) (map[string]string, map[string]process.SandboxReport, error) {
	if dir == "" {
		return nil, nil, nil
	}
	if explicit {
		if _, err := os.Stat(dir); err != nil {
			return nil, nil, fmt.Errorf("ARTIO_CONNECTORS_DIR: %w", err)
		}
	}
	// Signatures and the sandbox are artio-connect's: trusted keys
	// (ARTIO_CONNECTORS_TRUSTED_KEYS) make a valid signature a condition of
	// running a connector at all, and on Linux each run is sandboxed
	// (ARTIO_CONNECTORS_SANDBOX, ARTIO_CONNECTORS_SANDBOX_READ). A setting
	// that cannot be read fails every connect command, before anything runs.
	opts, err := process.OptionsFromEnv()
	if err != nil {
		return nil, nil, err
	}
	// With an allow-list, an unlisted or altered executable is refused
	// before anything in the directory is run (connect_allow.go), and the
	// operator has pinned every digest, so artio-connect's warning that
	// signatures are not checked is not printed.
	if allow := os.Getenv(connectorsAllowEnv); allow != "" {
		if err := checkConnectorAllowList(dir, allow); err != nil {
			return nil, nil, err
		}
		opts.DigestsPinned = true
	}
	found, err := process.RegisterDirWith(dir, opts)
	if err != nil {
		return nil, nil, err
	}
	paths := make(map[string]string, len(found))
	boxes := make(map[string]process.SandboxReport, len(found))
	for _, c := range found {
		paths[c.Kind] = c.Path
		boxes[c.Kind] = c.Sandbox
	}
	return paths, boxes, nil
}

func printKinds(external map[string]string) int {
	type kind struct {
		Kind     string `json:"kind"`
		Describe string `json:"describe"`
		Listable bool   `json:"listable"`
		Keys     bool   `json:"keys"`
		// Where the connector comes from: "compiled-in", or "external" with
		// the executable's path.
		Source string `json:"source"`
		Path   string `json:"path,omitempty"`
		// V2 is what the connector declares under contract v2, when it
		// has a v2 side of its own.
		V2 *connectv2.Capabilities `json:"v2,omitempty"`
	}
	out := []kind{}
	for _, k := range connect.Kinds() {
		r, _ := connect.Lookup(k)
		source, path := "compiled-in", ""
		if p, ok := external[k]; ok {
			source, path = "external", p
		}
		var v2 *connectv2.Capabilities
		if connectv2.Native(k) {
			if r2, err := connectv2.Lookup(k); err == nil {
				v2 = &r2.Capabilities
			}
		}
		out = append(out, kind{Kind: k, Describe: r.Describe, Listable: r.Tables != nil, Keys: r.Keys != nil,
			Source: source, Path: path, V2: v2})
	}
	// The contract's version is the artio-connect module's, fixed when this
	// binary was built; there is no separate number to report.
	if err := json.NewEncoder(os.Stdout).Encode(map[string]any{"connectors": out}); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

// connectListTables prints what the source holds, in -list-tables' shape for
// the sql path, so the authoring API reads both the same way.
func connectListTables(ctx context.Context, reg connect.Registration, cfg connect.Config, schema string) int {
	if reg.Tables == nil {
		fmt.Fprintf(os.Stderr, "connect: the %s connector cannot list its tables; name one\n", reg.Kind)
		return 1
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	tables, err := reg.Tables(ctx, cfg, connect.TablesRequest{Schema: schema})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	out := make([]map[string]string, 0, len(tables))
	for _, t := range tables {
		q := t.Name
		if t.Schema != "" {
			q = t.Schema + "." + t.Name
		}
		out = append(out, map[string]string{"schema": t.Schema, "name": t.Name, "kind": t.Kind, "qualified": q})
	}
	return encodeJSON(map[string]any{"tables": out})
}

// connectDescribeKeys prints -describe-keys' shape: a connector declares a
// primary key and NOT NULL columns; uniques, identities and rowversions are
// sql-catalog notions it has no way to report, and are left empty.
func connectDescribeKeys(ctx context.Context, reg connect.Registration, cfg connect.Config, req connect.KeysRequest) int {
	if reg.Keys == nil {
		fmt.Fprintf(os.Stderr, "connect: the %s connector cannot describe keys\n", reg.Kind)
		return 1
	}
	ctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	keys, err := reg.Keys(ctx, cfg, req)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	out := make([]map[string]any, 0, len(keys))
	for _, k := range keys {
		q := k.Name
		if k.Schema != "" {
			q = k.Schema + "." + k.Name
		}
		out = append(out, map[string]any{
			"schema": k.Schema, "name": k.Name, "qualified": q,
			"primary_key": nonNil(k.PrimaryKey), "unique": [][]string{}, "identity": []string{},
			"rowversion": []string{}, "not_null": nonNil(k.NotNull),
		})
	}
	return encodeJSON(map[string]any{"tables": out, "dialect": reg.Kind})
}

// connectSample prints up to limit rows with the schema, or only the schema
// when limit is 0, in the shapes -sample and -schema-only give for sql.
func connectSample(ctx context.Context, reg connect.Registration, cfg connect.Config, limit int) int {
	if cfg.Location == "" && cfg.Options["query"] == "" {
		fmt.Fprintln(os.Stderr, "connect requires -location or -query")
		return 2
	}
	src, err := reg.Open(ctx, cfg)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer src.Close()
	cols := src.Columns()
	fields := fieldsFor(cols)
	// A row is an object keyed by column, as the sql path's -sample gives it:
	// the authoring API reads both the same way, and a row as a bare list
	// failed every table it proposed.
	rows := []map[string]any{}
	for len(rows) < limit {
		values, present, err := src.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		row := make(map[string]any, len(cols))
		for i, c := range cols {
			row[c] = nil
			if i < len(values) && (present == nil || present[i]) {
				row[c] = values[i]
			}
		}
		rows = append(rows, row)
	}
	body := map[string]any{"fields": fields, "fingerprint": manifest.Fingerprint(fields)}
	if limit > 0 {
		body["columns"], body["rows"] = cols, rows
	}
	return encodeJSON(body)
}

func encodeJSON(v any) int {
	if err := json.NewEncoder(os.Stdout).Encode(v); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}
