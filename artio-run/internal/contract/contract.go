// Package contract defines the per-JOB pipeline contract: source, schema,
// load semantics, DQ rules, policy. Contracts are YAML files in git;
// everything needed during every runtime lives here, per-run outcomes
// live in manifests.
package contract

import (
	"bytes"
	"context"
	"errors"
	"io"
	"sync"
	"time"

	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-secrets"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strings"

	"gopkg.in/yaml.v3"
)

type Field struct {
	Name     string `yaml:"name" json:"name"`
	Type     string `yaml:"type" json:"type"`
	Nullable bool   `yaml:"nullable" json:"nullable"`

	// Target renames the column in the destination. Empty means the source
	// name is used, which is what every contract written before this field
	// existed means — so the default is the old behaviour exactly.
	//
	// It is deliberately NOT part of the fingerprint: the fingerprint answers
	// "did the source schema change", and what we choose to call a column
	// downstream is not a fact about the source. Adding an alias to a running
	// pipeline must not read as drift.
	Target string `yaml:"target,omitempty" json:"target,omitempty"`

	// PhysicalType is what the column is written as in the Parquet file, and
	// IcebergType is what it becomes in the table. Both are recorded by
	// artio-extract from the writer's own schema — Type above is a SOURCE
	// descriptor and answers neither question. `display:cat0:x10` shown in a
	// column headed "destination" is not imprecise, it is false: the
	// destination holds a string.
	//
	// Outside the fingerprint, like Target: they describe writer mapping
	// choices, and the fingerprint exists to change when the SOURCE changes.
	PhysicalType string `yaml:"physical_type,omitempty" json:"physical_type,omitempty"`
	IcebergType  string `yaml:"iceberg_type,omitempty" json:"iceberg_type,omitempty"`

	// Skip leaves the column out of the destination entirely. The column is
	// absent from the written file, not written and then ignored.
	//
	// Outside the fingerprint, like Target: the column still exists at the
	// source, and the fingerprint's job is to notice when that stops being
	// true. A skipped column that vanishes upstream is still drift, and
	// excluding it from the fingerprint would hide exactly that.
	Skip bool `yaml:"skip,omitempty" json:"skip,omitempty"`
}

// DestinationType is the column's type in the table, or "" when unknown.
//
// Empty is a real answer and is reported as unknown rather than filled with a
// guess. Nothing in this platform maps a source type to an Iceberg type on its
// own — artio-load checks names and says as much — so a plausible-looking type
// here would be indistinguishable from a known one.
func (f Field) DestinationType() string {
	return f.IcebergType
}

// TargetName is the column's name in the destination.
//
// Every component that needs to name a destination column goes through here,
// so there is one answer rather than one per call site. That matters more than
// it looks: this platform has already shipped a bug where the Parquet writer
// and the manifest disagreed about a column's name, and the upsert failed with
// `key column "CUSTOMER-ID" not in batch`.
func (f Field) TargetName() string {
	if f.Target != "" {
		return f.Target
	}
	return f.Name
}

type LineageRef struct {
	Namespace string `yaml:"namespace" json:"namespace"`
	Name      string `yaml:"name" json:"name"`
}

type Source struct {
	Kind   string `yaml:"kind"`   // sql | unload | files | kafka, or a connector's kind
	Engine string `yaml:"engine"` // sql kind
	DSNRef string `yaml:"dsn_ref"`
	Table  string `yaml:"table"`
	Query  string `yaml:"query"`
	// Options are a connector's own settings (host, user, tls, ...), for a
	// source read through the published connector contract (artio-connect).
	// Never a credential: that is dsn_ref, resolved by the platform.
	Options  map[string]string `yaml:"options,omitempty"`
	Loadcard string            `yaml:"loadcard"` // unload kind: DB2 LOAD control card
	Copybook string            `yaml:"copybook"` // unload kind: COBOL copybook (alternative)

	// Contract is the connector contract a connector source is read through:
	// v1 (the default) or v2, which is EXPERIMENTAL as it is in
	// artio-connect. v2 lands the same rows as v1; it pushes the projection
	// and the watermark's bound to a connector that can take them, reads its
	// splits ahead, and allows extract.watermark_column. A connector without
	// a v2 side is read through v1 either way.
	Contract string `yaml:"contract,omitempty"`

	// Layout describes a positional ASCII file by column positions, for a flat
	// file that is not from a mainframe. The person who has such a file has the
	// positions — 1 to 10 is the first name — not a COBOL copybook, and asking
	// for one asks them to learn a mainframe notation to read a file that has
	// nothing to do with one.
	Layout   []LayoutField `yaml:"layout,omitempty"`
	Data     string        `yaml:"data"`      // unload kind
	CodePage string        `yaml:"code_page"` // unload kind

	// Encoding is how the bytes are encoded: ebcdic (the default, and what a
	// mainframe UNLOAD is) or ascii.
	//
	// A positional file is not necessarily a mainframe one, and there was no
	// way to say so: code_page was the only setting and it was forced to cp037
	// for every unload. An ASCII layout decoded as EBCDIC does not fail — it
	// produces a table of plausible-looking rubbish, which is the worst way for
	// this to be wrong.
	Encoding string `yaml:"encoding,omitempty"`

	// AsciiCharset selects the ASCII variant: ascii, latin1 or windows-1252.
	// Meaningless under ebcdic, where code_page does that job.
	AsciiCharset string `yaml:"ascii_charset,omitempty"`

	// SkipFramingCheck stops the extract refusing a record_format the file's
	// own descriptors contradict.
	//
	// The check reads the head of the file and only contradicts a confident
	// reading. This is the way out if it is ever confidently wrong.
	SkipFramingCheck bool `yaml:"skip_framing_check,omitempty"`

	// RecordFormat is how records are framed: fixed, rdw or bdw. Empty means
	// fixed.
	//
	// Independent of Encoding — an EBCDIC file may be any of the three. It had
	// no setting, so every contract decoded as fixed and a variable-length file
	// produced plausible rubbish rather than an error.
	RecordFormat string `yaml:"record_format,omitempty"`
	Path         string `yaml:"path"` // files kind
	// ArchiveTo is where a file source's file is moved once a run has
	// ingested it: the last step of a successful run, so the landing
	// directory empties as the job succeeds and a re-run reads the file from
	// where the manifest says it went. Empty leaves the file where it landed.
	ArchiveTo string `yaml:"archive_to,omitempty"`
	// Stream sources. Brokers is an address, not a credential, so unlike
	// dsn_ref it is written plainly; a topic is what a table is to a database.
	Brokers string `yaml:"brokers"`
	// BrokersRef names the brokers instead, for a contract that runs where
	// the address differs from machine to machine (env:, file:, vault:, ...),
	// resolved when the run starts. One of brokers and brokers_ref.
	BrokersRef string `yaml:"brokers_ref,omitempty"`
	Topic      string `yaml:"topic"`

	// NoHeader says the first line of a delimited file is data rather than
	// column names. The columns then arrive as c1, c2 and so on, and
	// schema.fields renames them — the mapping that already exists to fix a
	// badly named header, so a column gets its real name in one place rather
	// than two.
	NoHeader bool `yaml:"no_header,omitempty"`

	// Delimiter overrides the comma. One character; empty means comma.
	Delimiter string `yaml:"delimiter,omitempty"`

	// Format is the layout of a files-kind source: csv, jsonl or avro.
	//
	// Its presence is what distinguishes a file that has to be converted from
	// one that is already Parquet and can be committed as it stands. Without
	// it, csv/jsonl/avro sources could be authored and never run — the loader
	// adds source files to the table unchanged, so anything that is not
	// already Parquet had nowhere to go.
	Format  string     `yaml:"format,omitempty"`
	Lineage LineageRef `yaml:"lineage"`
}

// LayoutField is one column of a positional file. Start and End are 1-based
// and inclusive, which is how a layout is written down and how somebody
// reading the file counts.
type LayoutField struct {
	Name  string `yaml:"name" json:"name"`
	Start int    `yaml:"start" json:"start"`
	End   int    `yaml:"end" json:"end"`
}

type Extract struct {
	Parallel        int    `yaml:"parallel"`
	PartitionColumn string `yaml:"partition_column"`
	WatermarkColumn string `yaml:"watermark_column"`

	// SplitStrategy overrides how a parallel read is divided: range, ntile or
	// pagination. Empty means the extractor chooses from what the column
	// actually looks like, which is the right answer nearly always.
	//
	// It belongs here rather than in an environment variable because it
	// changes how a pipeline reads its source, and that is a property of the
	// pipeline — recorded with it, reviewed with it, and the same on every
	// machine that runs it.
	SplitStrategy string `yaml:"split_strategy,omitempty"`

	// ShardBytes rolls the output to a new file at about this many bytes.
	// Zero means the engine's default of 128MB.
	//
	// It belongs to the pipeline rather than to a machine because it is a
	// memory decision as much as a file-size one: the writer holds a row group
	// plus the shard being assembled, so a host with little memory wants
	// smaller shards and a host with plenty can afford larger ones. Recording
	// it here means the same pipeline behaves the same way wherever it runs,
	// and that somebody reviewing the contract can see the choice.
	ShardBytes int64 `yaml:"shard_bytes,omitempty"`

	// TokenizeWorkers is how many goroutines may encipher one batch. Zero
	// means the engine's default of 4.
	//
	// The companion to ShardBytes: that one is the memory budget, this is the
	// CPU budget. Both live here for the same reason — the job runs on the
	// source system, a database host or a mainframe LPAR that belongs to
	// somebody else and is doing other work, so how much of it we take is the
	// operator's decision and has to be visible to whoever reviews the
	// contract rather than buried in an environment variable on one machine.
	//
	// Tokenization is the most expensive thing a pipeline does, so this is the
	// knob that matters when a window is tight. Measured on 400k rows with
	// three enciphered columns, the tokenizing part of the run takes 1.67s at
	// one worker, 0.80s at four and 0.65s at six; past six the curve flattens
	// because the read and the write are still serial.
	TokenizeWorkers int `yaml:"tokenize_workers,omitempty"`

	// VaultConcurrency is how many tokenize requests may be in flight at once.
	// Zero means the engine's default of 4.
	//
	// The third budget, and the only one that is not about this machine.
	// ShardBytes bounds our memory and TokenizeWorkers bounds our CPU; this
	// bounds the load we put on somebody else's service. The vault is shared —
	// an authorisation service with card traffic on it — so a bulk load that
	// helps itself to all of it is a bulk load that takes down payments.
	//
	// It is a separate number from TokenizeWorkers because the two constrain
	// different things: FPE is arithmetic here, bounded by cores, while this is
	// a round trip, bounded by what the vault can absorb. A value that is right
	// for one says nothing about the other.
	VaultConcurrency int `yaml:"vault_concurrency,omitempty"`

	// DecodeWorkers is how many record ranges are decoded at once. Zero or one
	// reads on a single core.
	//
	// record_format fixed only — not an EBCDIC limit but an arithmetic one:
	// RDW and BDW need a boundary index before anything can be split.
	//
	//   - Composes with ShardBytes: that sets piece size, this sets how many
	//     are open, and together they hold residency flat.
	//   - 8 saturated 12 cores (1056s -> 258s at 50M). Re-measure per host.
	DecodeWorkers int `yaml:"decode_workers,omitempty"`

	// BatchRows is how many records are decoded before the batch is handed on.
	// Zero means 8192. It is the unit every later stage works in, so it also
	// sets how much work one vault round trip carries.
	//
	// A memory trade: one batch is held per decode worker. 32768 measured 13%
	// faster for 2.1x memory; 100000 was no faster for 6.1x.
	BatchRows int `yaml:"batch_rows,omitempty"`

	// VaultWindow is the most values in one tokenize request. Zero means 10000.
	// One request is one transaction, so this is the commit granularity of the
	// assign path.
	//
	// Note the client also splits a batch across VaultConcurrency, so the
	// request that arrives is the smaller of the two.
	VaultWindow int `yaml:"vault_window,omitempty"`
}

type Transfer struct {
	Provider string `yaml:"provider"`
	Bucket   string `yaml:"bucket"`
	DestPath string `yaml:"dest_path"`
	Backend  string `yaml:"backend"`
	AuthRef  string `yaml:"auth_ref"`
}

type SCD2 struct {
	EffectiveFrom     string   `yaml:"effective_from"`
	EffectiveToColumn string   `yaml:"effective_to_column"`
	CurrentFlagColumn string   `yaml:"current_flag_column"`
	EndOfTime         string   `yaml:"end_of_time"`
	TrackColumns      []string `yaml:"track_columns"`
}

type LoadSpec struct {
	Mode string   `yaml:"mode"` // append | upsert | snapshot | scd2
	Keys []string `yaml:"keys"`
	SCD2 *SCD2    `yaml:"scd2"`
	// PartitionBy, for mode snapshot, is the column the table is
	// partitioned by and the run owns one value of: an added column such as
	// business_date, so a full daily snapshot replaces its own day and no
	// other. PartitionValue is what this run's value is, a literal or a
	// ${...} reference; it defaults to the added column's own value, and to
	// ${run.business_date} for a source column.
	PartitionBy    string `yaml:"partition_by,omitempty"`
	PartitionValue string `yaml:"partition_value,omitempty"`
}

// SnapshotPartitionValue is what a snapshot run's partition is worth: the
// declared value, else the added column's value, else the business date.
func (c *Contract) SnapshotPartitionValue() string {
	if v := strings.TrimSpace(c.Destination.Load.PartitionValue); v != "" {
		return v
	}
	for _, a := range c.Schema.Added {
		if a.Name == c.Destination.Load.PartitionBy {
			return a.Value
		}
	}
	return RefBusinessDate
}

type Catalog struct {
	Provider string `yaml:"provider"`
	Type     string `yaml:"type"` // deprecated alias for provider
	URI      string `yaml:"uri"`
	PropsRef string `yaml:"props_ref"`

	// Name is set when the contract names its catalog (catalog: bank-lake)
	// rather than describing it; the fields above are then filled in from
	// the catalogs file, and entry is what they came from. See catalogs.go.
	Name  string        `yaml:"-"`
	entry *CatalogEntry `yaml:"-"`

	// landed is the landed prefix the entry gave a primary catalog, so an
	// environment that later points landed_prefix elsewhere is seen to have
	// written somewhere the entry does not describe. See egress.go.
	landed string
}

// AlsoCatalog is a further catalog the same load is committed into, over
// the copy of the run's files that one of the destination's mirrors holds.
//
// A mirror is a store, not a catalog: the extract writes every shard to it
// in the same pass as the primary, byte-identical, and nothing there is a
// table until a catalog is told. This is the telling. Each entry is a
// catalog by its own provider, endpoint and properties, and the mirror it
// reads from, which must be one of destination.mirrors. The load runs once
// more per entry with that catalog and that prefix: the same table name,
// the same partition replaced, the same schema evolution, the same name
// mapping upkeep, the same classification onto the catalog's own column
// metadata. It fails closed like a mirror does — a catalog that did not get
// the commit fails the run and is named — because a table believed to be
// in a catalog and absent from it is worse than one nobody claimed.
type AlsoCatalog struct {
	Name    string  `yaml:"name"`
	Catalog Catalog `yaml:"catalog"`
	Mirror  string  `yaml:"mirror"`
}

// TablePrefix is the mirror that names no location: the catalog is asked
// where its table lives and the files land there. artio-load spells its
// -object-prefix the same way, and the runner passes this through as one.
const TablePrefix = "@table"

// TableRelativeMirror reports whether a catalogs_also entry defers to its
// table's own location instead of reading one of destination.mirrors.
func TableRelativeMirror(mirror string) bool {
	return strings.EqualFold(strings.TrimSpace(mirror), TablePrefix)
}

// catalogProvider is what a catalog block declares, with the deprecated type
// standing in when provider is absent.
func catalogProvider(cat Catalog) string {
	p := strings.TrimSpace(cat.Provider)
	if p == "" {
		p = strings.TrimSpace(cat.Type)
	}
	return strings.ToLower(p)
}

// unityDestination reports whether the catalog this contract's table is
// named for is Unity. Only the primary: an also-catalog is addressed over
// the Iceberg REST endpoint, which scopes the catalog by the prefix it
// advertises, so the table there is namespace.table like every other REST
// catalog, and the column tags are qualified with the catalog the properties
// name rather than with the table's own words.
func unityDestination(c *Contract) bool {
	return catalogProvider(c.Destination.Catalog) == "unity"
}

// threePart reports whether a table is named catalog.schema.table, with
// nothing empty.
func threePart(table string) bool {
	parts := strings.Split(strings.TrimSpace(table), ".")
	if len(parts) != 3 {
		return false
	}
	for _, p := range parts {
		if strings.TrimSpace(p) == "" {
			return false
		}
	}
	return true
}

// PathsFor is where a location differs from the machine it was authored on.
//
// Every field is optional: what an environment does not state, it inherits.
type PathsFor struct {
	Data         string   `yaml:"data,omitempty"`
	Copybook     string   `yaml:"copybook,omitempty"`
	Loadcard     string   `yaml:"loadcard,omitempty"`
	Path         string   `yaml:"path,omitempty"`
	DestPath     string   `yaml:"dest_path,omitempty"`
	LandedPrefix string   `yaml:"landed_prefix,omitempty"`
	Mirrors      []string `yaml:"mirrors,omitempty"`
}

type Destination struct {
	Format  string  `yaml:"format"`
	Catalog Catalog `yaml:"catalog"`
	Table   string  `yaml:"table"`

	// CreateIfAbsent lets the run create the destination table from this
	// contract's schema when the catalog does not have it.
	//
	// Off unless asked for, and recorded here rather than implied by a run's
	// behaviour: creating a table in a governed catalog is a decision, and a
	// decision belongs in the document that gets reviewed. A pipeline promoted
	// to a new environment can then stand itself up, while a mistyped table
	// name in a contract that did not ask still stops the run instead of
	// quietly inventing something.
	CreateIfAbsent bool `yaml:"create_if_absent,omitempty"`

	Load         LoadSpec `yaml:"load"`
	LandedPrefix string   `yaml:"landed_prefix"`

	// Mirrors are further locations every shard is written to, in the same
	// pass as the primary.
	//
	// One read of the source, so the copies cannot disagree, and any location
	// failing fails the run — a copy believed to exist and absent is worse
	// than no copy at all.
	Mirrors []string `yaml:"mirrors,omitempty"`

	// CatalogsAlso are further catalogs the same load is committed into,
	// each over one of the mirrors. See AlsoCatalog.
	CatalogsAlso []AlsoCatalog `yaml:"catalogs_also,omitempty"`

	// SchemaEvolution says what a run may do when the written file carries a
	// column the table does not have: none (fail, the default), add (append
	// them), or force (also permit changes Iceberg classes as incompatible).
	//
	// Separate from policy.on_drift, which is about the *source* changing
	// shape. This is about the destination being behind, and they are
	// different decisions — an operator may well want to be told the source
	// changed and still have the table follow it.
	SchemaEvolution string     `yaml:"schema_evolution,omitempty"`
	Lineage         LineageRef `yaml:"lineage"`

	// Egress is what this destination may receive: protected (every
	// classified column leaves protected) or permitted (classified columns may
	// be carried in the clear, for a lake on site). Optional, and it speaks
	// for every place the run writes; the run can state it too, a catalogs
	// entry for its own lake, protected wins, and with nothing stated a
	// destination that is not a local path is protected. See egress.go.
	Egress EgressPolicy `yaml:"egress,omitempty"`
}

type Policy struct {
	SchemaCheck string `yaml:"schema_check"` // fingerprint | names
	OnDrift     string `yaml:"on_drift"`     // fail (v1)
}

type Rule struct {
	Check   string   `yaml:"check"`
	Column  string   `yaml:"column"`
	Columns []string `yaml:"columns"`
	Values  []string `yaml:"values"`
	Pattern string   `yaml:"pattern"`
	Min     *float64 `yaml:"min"`
	Max     *float64 `yaml:"max"`
	Value   *float64 `yaml:"value"`
	Scope   string   `yaml:"scope"`
	OnFail  string   `yaml:"on_fail"` // fail | warn
}

type DQ struct {
	Rules []Rule `yaml:"rules"`
}

type RunSpec struct {
	Flow string `yaml:"flow"`
}

const (
	FlowExtractIngest         = "extract-ingest"
	FlowExtractTransferIngest = "extract-transfer-ingest"
	FlowTransferIngest        = "transfer-ingest"
	FlowIngestOnly            = "ingest-only"

	// FlowDirectIngest extracts straight to the destination and commits the
	// files by reference — no local staging, no copy.
	//
	// The staged shape exists because the stages once ran on different
	// machines: extract wrote a file, something moved it, load read it back.
	// On one host that round-trip is a full write and a full read of the whole
	// dataset, plus a second hash pass, to hand bytes between two processes
	// that could have shared them.
	//
	// This keeps everything the manifest buys — the digests, drift detection,
	// history-scoped DQ, lineage — and drops only the serialise-to-local-disk
	// step. The hash is computed as the data is written, so nothing is read
	// twice.
	//
	// Distinct from the legacy "direct" alias below, which has always meant
	// extract-ingest and still does; renaming that would quietly change what
	// existing contracts do.
	FlowDirectIngest = "direct-ingest"
)

type Schema struct {
	Fields []Field `yaml:"fields"`

	// Added are destination columns with no source column behind them —
	// process timestamps, batch dates, a source-system label. See computed.go.
	//
	// Outside the fingerprint, like Target and Skip: they are not facts about
	// the source, and adding one must not read as source drift.
	Added []AddedColumn `yaml:"added,omitempty"`
}

type Contract struct {
	Version int    `yaml:"contract"`
	Name    string `yaml:"name"`

	// Paths is where locations differ from the machine this was authored on,
	// keyed by environment.
	//
	// The authored paths are the default and are what every environment uses.
	// An environment states only what it does differently, and stating nothing
	// at all is the ordinary case.
	Paths map[string]PathsFor `yaml:"paths,omitempty"`

	// Environment is which of those was selected for this run. Not read from
	// the document; set by LoadFor so the manifest can record what was used.
	Environment string `yaml:"-"`

	// EnvironmentNotice is set when the selected environment had no entry, so
	// the authored paths were inherited. Worth saying: a name with nothing to
	// say and a misspelt one look the same from here.
	EnvironmentNotice string `yaml:"-"`

	// Description is what this pipeline is for, in the author's words.
	//
	// It travels into the run manifest rather than staying in the authoring
	// tool, because that is where lineage is read from. A catalog entry that
	// can say "nightly claims feed from the AS/400, owned by payments ops" is
	// worth more to whoever inherits this than the table name and a
	// fingerprint, and there is nowhere else that sentence can come from — it
	// is not derivable from the source, the schema, or the code.
	//
	// Optional and unvalidated. It is prose for people; nothing branches on it.
	Description string `yaml:"description,omitempty"`

	Labels      map[string]string `yaml:"labels"`
	Source      Source            `yaml:"source"`
	Extract     Extract           `yaml:"extract"`
	Schema      Schema            `yaml:"schema"`
	Transfer    *Transfer         `yaml:"transfer"`
	Destination Destination       `yaml:"destination"`
	Policy      Policy            `yaml:"policy"`
	// Tokenization is optional: a contract may protect nothing. When present
	// it names the columns artio-custody handles and how. See tokenization.go.
	Tokenization *Tokenization `yaml:"tokenization"`
	DQ           DQ            `yaml:"dq"`
	Run          RunSpec       `yaml:"run"`

	// Provenance names the people behind the contract: who vetted the
	// classification, and who put this version in the repository. The runner
	// does not act on it — it carries it into the run manifest, which is
	// where an evidence pack is assembled from and where somebody asking
	// "who declared this column safe?" will look.
	//
	// It has to be declared here even though nothing reads it, because the
	// decoder runs with KnownFields(true): a key this type does not have is a
	// refusal, not a warning. That is the right default and it means the
	// authoring API cannot add a field to a contract without the runner
	// being taught it exists.
	Provenance map[string]string `yaml:"provenance,omitempty"`
}

// LoadForWithCapabilities reads a contract as the named environment sees it,
// validated against explicit engine capabilities.
//
// Both halves matter and they were added on different branches. The authored
// paths are the default and are what every environment uses; paths[env]
// overrides only what that one states differently, and the override is applied
// before validation so it is checked exactly like an authored value rather
// than slipping in behind one. Capabilities decide what the loader binary can
// actually be asked to do, so a contract naming something this build cannot
// run is refused here rather than at the step that would have run it.
func LoadForWithCapabilities(path, env string, caps Capabilities) (*Contract, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c Contract
	// KnownFields: a key the contract type does not have is an error, not a
	// silence.
	//
	// It used to be a silence, and that is worse than it sounds for a platform
	// whose interface is the contract. A misspelled key, or a real key at the
	// wrong nesting level, parsed cleanly and did nothing — validation printed
	// the fingerprint and said the contract was fine. The qualification
	// exercise wrote `props:` under `destination.catalog`, where the field is
	// `props_ref`; the S3 settings it declared were dropped on the floor and
	// the runs only worked because the environment happened to carry the same
	// endpoint. It took moving the pipeline onto Kubernetes, where the
	// endpoint was a hostname rather than an IP, for the missing setting to
	// show up at all — as a failed write, several components away from the
	// line that caused it.
	dec := yaml.NewDecoder(bytes.NewReader(b))
	dec.KnownFields(true)
	if err := dec.Decode(&c); err != nil && !errors.Is(err, io.EOF) {
		return nil, fmt.Errorf("parse contract %s: %w", path, err)
	}
	if err := c.resolveCatalogs(); err != nil {
		return nil, fmt.Errorf("contract %s: %w", path, err)
	}
	if err := c.applyEnvironment(env); err != nil {
		return nil, fmt.Errorf("contract %s: %w", path, err)
	}
	c.applyDefaults()
	if err := c.ValidateWith(caps); err != nil {
		return nil, fmt.Errorf("contract %s: %w", path, err)
	}
	return &c, nil
}

// Load reads, defaults, and validates a contract file with the authored paths
// and this build's default capabilities.
func Load(path string) (*Contract, error) {
	return LoadForWithCapabilities(path, "", DefaultCapabilities())
}

// LoadFor reads a contract as the named environment sees it.
func LoadFor(path, env string) (*Contract, error) {
	return LoadForWithCapabilities(path, env, DefaultCapabilities())
}

// LoadWithCapabilities loads and validates against explicit engine
// capabilities, using the authored paths.
func LoadWithCapabilities(path string, caps Capabilities) (*Contract, error) {
	return LoadForWithCapabilities(path, "", caps)
}

// applyEnvironment overwrites the locations this environment states
// differently. Nothing declared, or nothing declared for this one, leaves the
// contract exactly as authored.
func (c *Contract) applyEnvironment(env string) error {
	c.Environment = env
	if len(c.Paths) == 0 || env == "" {
		return nil
	}
	p, ok := c.Paths[env]
	if !ok {
		// An environment with nothing to say inherits everything, which is the
		// point: only what differs is written down. Said out loud rather than
		// silently, because this is also what a misspelt name looks like, and
		// the two are indistinguishable from here.
		known := make([]string, 0, len(c.Paths))
		for k := range c.Paths {
			known = append(known, k)
		}
		sort.Strings(known)
		c.EnvironmentNotice = fmt.Sprintf(
			"environment %q states no paths of its own, so the authored paths "+
				"are being used; this contract describes %s",
			env, strings.Join(known, ", "))
		return nil
	}
	if p.Data != "" {
		c.Source.Data = p.Data
	}
	if p.Copybook != "" {
		c.Source.Copybook = p.Copybook
	}
	if p.Loadcard != "" {
		c.Source.Loadcard = p.Loadcard
	}
	if p.Path != "" {
		c.Source.Path = p.Path
	}
	if p.DestPath != "" && c.Transfer != nil {
		c.Transfer.DestPath = p.DestPath
	}
	if p.LandedPrefix != "" {
		c.Destination.LandedPrefix = p.LandedPrefix
	}
	if p.Mirrors != nil {
		c.Destination.Mirrors = p.Mirrors
	}
	return nil
}

func (c *Contract) applyDefaults() {
	c.Tokenization.applyDefaults()
	if c.Policy.SchemaCheck == "" {
		c.Policy.SchemaCheck = "fingerprint"
	}
	if c.Policy.OnDrift == "" {
		c.Policy.OnDrift = "fail"
	}
	if c.Destination.Load.Mode == "" {
		c.Destination.Load.Mode = "append"
	}
	if c.Source.Kind == "unload" {
		if c.Source.Encoding == "" {
			c.Source.Encoding = "ebcdic"
		}
		// Only under EBCDIC. Defaulting a code page for an ASCII file states a
		// fact about it that is not true, and it used to be stated for every
		// unload regardless.
		if c.Source.Encoding == "ebcdic" && c.Source.CodePage == "" {
			c.Source.CodePage = "cp037"
		}
		if c.Source.RecordFormat == "" {
			c.Source.RecordFormat = "fixed"
		}
	}
	if c.Destination.Format == "" {
		c.Destination.Format = "iceberg"
	}
	for i := range c.Destination.CatalogsAlso {
		a := &c.Destination.CatalogsAlso[i]
		if a.Catalog.Provider == "" {
			a.Catalog.Provider = a.Catalog.Type
		}
		if a.Catalog.Provider == "" {
			a.Catalog.Provider = "rest"
		}
		a.Catalog.Type = a.Catalog.Provider
	}
	if c.Destination.Catalog.Provider == "" {
		c.Destination.Catalog.Provider = c.Destination.Catalog.Type
	}
	if c.Destination.Catalog.Provider == "" {
		c.Destination.Catalog.Provider = "rest"
	}
	if c.Destination.Catalog.Type == "" {
		c.Destination.Catalog.Type = c.Destination.Catalog.Provider
	}
	for i := range c.DQ.Rules {
		if c.DQ.Rules[i].OnFail == "" {
			c.DQ.Rules[i].OnFail = "fail"
		}
	}
	if s := c.Destination.Load.SCD2; s != nil {
		if s.EffectiveToColumn == "" {
			s.EffectiveToColumn = "EFFECTIVE_TO"
		}
		if s.EndOfTime == "" {
			s.EndOfTime = "9999-12-31T00:00:00"
		}
	}
}

var validChecks = map[string]bool{
	"not_null": true, "accepted_range": true, "accepted_values": true,
	"matches_pattern": true, "max_length": true,
	"unique": true, "row_count_min": true, "row_count_delta_pct_max": true,
}

// AggregateChecks is the closed aggregate tier.
var AggregateChecks = map[string]bool{
	"unique": true, "row_count_min": true, "row_count_delta_pct_max": true,
}

// Capabilities declares what the engine that will execute a contract can
// actually do. A contract is validated against these, so a control the binary
// does not implement is refused at authoring instead of riding along in the
// paperwork as a promise nothing keeps — which is how luhn_scan spent a
// release being validated, rendered, and never once performed.
//
// The zero value is the honest default: everything optional off.
type Capabilities struct {
	// Delta: the Delta Lake writer. delta-go is too rudimentary to stand
	// behind (and cannot share a binary with the Iceberg path), so delta is
	// refused unless whoever built this toolchain says otherwise. The loader's
	// -tags delta build still works; it just needs a validator that admits it.
	Delta bool

	// LuhnScan: tokenization.dlp.luhn_scan. Designed and schema'd; no code
	// performs the scan yet.
	LuhnScan bool
}

// DefaultCapabilities is what this toolchain stands behind as built.
func DefaultCapabilities() Capabilities { return Capabilities{} }

// ValidateWith validates against explicit engine capabilities. A contract
// naming a capability the engine lacks is refused here, where someone is
// still reading, rather than at run time after extract has burned.
func (c *Contract) ValidateWith(caps Capabilities) error {
	if err := c.validate(caps); err != nil {
		return err
	}
	if c.Tokenization != nil && !caps.LuhnScan && c.Tokenization.DLP != nil &&
		c.Tokenization.DLP.LuhnScan != "" {
		return fmt.Errorf(
			"tokenization.dlp.luhn_scan %q: this engine does not perform the "+
				"scan yet, and a contract that names a control nothing runs "+
				"asserts protection that does not exist",
			c.Tokenization.DLP.LuhnScan)
	}
	return nil
}

// Validate validates against DefaultCapabilities.
func (c *Contract) Validate() error {
	return c.ValidateWith(DefaultCapabilities())
}

func (c *Contract) validate(caps Capabilities) error {
	if c.Version != 1 {
		return fmt.Errorf("contract: %d unsupported (want 1)", c.Version)
	}
	if err := c.Tokenization.Validate(); err != nil {
		return err
	}
	if c.Name == "" {
		return fmt.Errorf("name is required")
	}
	if err := validateLineageRef("source.lineage", c.Source.Lineage); err != nil {
		return err
	}
	if err := validateLineageRef("destination.lineage", c.Destination.Lineage); err != nil {
		return err
	}
	switch c.Source.Kind {
	case "sql":
		if c.Source.Engine == "" || c.Source.DSNRef == "" {
			return fmt.Errorf("source kind %s requires engine and dsn_ref", c.Source.Kind)
		}
		if (c.Source.Table == "") == (c.Source.Query == "") {
			return fmt.Errorf("source requires exactly one of table or query")
		}
	case "unload":
		// Three ways to describe the record, and exactly one of them applies:
		// a DB2 LOAD card, a COBOL copybook, or the column positions of a
		// positional file. Two would be two opinions about the same bytes.
		described := 0
		for _, described_by := range []bool{
			c.Source.Loadcard != "", c.Source.Copybook != "", len(c.Source.Layout) > 0,
		} {
			if described_by {
				described++
			}
		}
		if described != 1 {
			return fmt.Errorf("source kind unload requires exactly one of " +
				"loadcard, copybook or layout")
		}
		for i, f := range c.Source.Layout {
			switch {
			case strings.TrimSpace(f.Name) == "":
				return fmt.Errorf("source.layout[%d] has no name", i)
			case f.Start < 1:
				return fmt.Errorf("source.layout %s starts at %d; positions are "+
					"1-based", f.Name, f.Start)
			case f.End < f.Start:
				return fmt.Errorf("source.layout %s ends at %d before it starts "+
					"at %d", f.Name, f.End, f.Start)
			}
		}
		if c.Source.Data == "" {
			return fmt.Errorf("source kind unload requires loadcard and data")
		}
	case "kafka":
		if c.Source.Brokers == "" && c.Source.BrokersRef == "" {
			return fmt.Errorf("source kind kafka requires brokers (or brokers_ref)")
		}
		if c.Source.Brokers != "" && c.Source.BrokersRef != "" {
			return fmt.Errorf("source kind kafka takes brokers or brokers_ref, not both")
		}
		if c.Source.Topic == "" {
			return fmt.Errorf("source kind kafka requires topic")
		}
		// A topic cannot be re-read to discover its columns, and inferring them
		// per run would move the fingerprint between runs — which is drift
		// detection reporting drift in itself. The declared schema is the
		// schema, so it has to be there.
		if len(c.Schema.Fields) == 0 {
			return fmt.Errorf(
				"source kind kafka requires schema.fields: a topic has no columns " +
					"to discover, so the contract's declared fields are the schema")
		}
	case "files":
		if c.Source.Path == "" {
			return fmt.Errorf("source kind files requires path")
		}
		switch c.Source.Format {
		case "", "parquet":
			// Already Parquet: copied to the destination prefix, never rewritten.
			if c.Flow() == FlowExtractIngest || c.Flow() == FlowExtractTransferIngest {
				return fmt.Errorf(
					"flow %s on a files source needs source.format (csv|jsonl|avro) — "+
						"a Parquet file has nothing to convert. Use direct-ingest, "+
						"which copies it to destination.landed_prefix and commits it",
					c.Flow())
			}
		case "csv", "jsonl", "avro":
			if c.Flow() == FlowIngestOnly || c.Flow() == FlowTransferIngest {
				return fmt.Errorf(
					"source.format %s needs converting to Parquet, which flow %s does "+
						"not do — it commits the source files unchanged. Use "+
						"extract-ingest", c.Source.Format, c.Flow())
			}
		default:
			return fmt.Errorf(
				"source.format %q invalid (csv|jsonl|avro|parquet)", c.Source.Format)
		}
	default:
		if !IsConnector(c.Source.Kind) {
			return fmt.Errorf(
				"source.kind %q invalid (sql|unload|files|kafka, or a connector's kind: lowercase letters, digits, - and _)", c.Source.Kind)
		}
		if err := c.validateConnector(); err != nil {
			return err
		}
	}
	if len(c.Source.Options) > 0 && !IsConnector(c.Source.Kind) {
		return fmt.Errorf("source.options is for a connector source, not kind %s", c.Source.Kind)
	}
	if c.Source.Contract != "" && !IsConnector(c.Source.Kind) {
		return fmt.Errorf("source.contract is for a connector source, not kind %s", c.Source.Kind)
	}
	if len(c.Schema.Fields) == 0 {
		return fmt.Errorf("schema.fields is required (scaffold generates it)")
	}
	if err := c.validateTargetNames(); err != nil {
		return err
	}
	if err := c.validateSkips(); err != nil {
		return err
	}
	if err := c.validateColumnReferences(); err != nil {
		return err
	}
	if c.Source.Query != "" {
		// A ${...} in the query is resolved at run time; an unknown one is
		// refused here, at authoring, not mid-run.
		if _, err := (RunValues{StartedAt: time.Unix(0, 0)}).Resolve(c.Source.Query); err != nil {
			return fmt.Errorf("source.query: %w", err)
		}
	}
	if err := c.validateAdded(); err != nil {
		return err
	}
	if err := c.validateDirect(); err != nil {
		return err
	}
	// A shard smaller than a row group is one file per row group: many objects,
	// no benefit. Below a megabyte it is almost certainly a units mistake —
	// megabytes typed where bytes were meant.
	if c.Extract.ShardBytes != 0 && c.Extract.ShardBytes < 1<<20 {
		return fmt.Errorf(
			"extract.shard_bytes is %d, which is under a megabyte: shards that "+
				"small are one file per row group. The value is in bytes — "+
				"134217728 is the 128MB default", c.Extract.ShardBytes)
	}
	// Negative is a typo, and a very large number is somebody assuming more
	// workers is strictly better. It is not: past about six the curve flattens
	// because the read and the write are still serial, and this runs on a host
	// that has other work to do.
	if c.Extract.TokenizeWorkers < 0 || c.Extract.TokenizeWorkers > 64 {
		return fmt.Errorf(
			"extract.tokenize_workers is %d; it is a count of goroutines "+
				"between 1 and 64, and 0 takes the default of 4. More is not "+
				"better past about six, and this runs on the source system",
			c.Extract.TokenizeWorkers)
	}
	if c.Extract.VaultConcurrency < 0 || c.Extract.VaultConcurrency > 64 {
		return fmt.Errorf(
			"extract.vault_concurrency is %d; it is a count of requests in "+
				"flight between 1 and 64, and 0 takes the default of 4. This one "+
				"is load on a shared service, not on this host",
			c.Extract.VaultConcurrency)
	}
	// Past the core count the ranges queue rather than run, and each one that
	// is running holds an open Parquet writer. Twelve measured no better than
	// eight on a twelve-core host.
	if c.Extract.DecodeWorkers < 0 || c.Extract.DecodeWorkers > 64 {
		return fmt.Errorf(
			"extract.decode_workers is %d; it is a count of record ranges "+
				"decoded at once, between 1 and 64, and 0 reads on a single "+
				"core. Past the host's core count they queue rather than run",
			c.Extract.DecodeWorkers)
	}
	// The floor is where a batch stops being worth its overhead; the ceiling is
	// memory. A batch is held whole, once per decode worker, so a large value
	// here multiplies by decode_workers before it is resident.
	if c.Extract.BatchRows < 0 || (c.Extract.BatchRows > 0 && c.Extract.BatchRows < 256) ||
		c.Extract.BatchRows > 1_000_000 {
		return fmt.Errorf(
			"extract.batch_rows is %d; it is a row count between 256 and "+
				"1000000, and 0 takes the default of 8192. Every decode worker "+
				"holds one batch, so this multiplies by decode_workers before "+
				"it is resident", c.Extract.BatchRows)
	}
	// The ceiling is the endpoint's body limit rather than a round number:
	// MaxBatchRequestBytes is 64MiB against a PAN of about twenty characters.
	if c.Extract.VaultWindow < 0 || (c.Extract.VaultWindow > 0 && c.Extract.VaultWindow < 256) ||
		c.Extract.VaultWindow > 1_000_000 {
		return fmt.Errorf(
			"extract.vault_window is %d; it is a value count between 256 and "+
				"1000000, and 0 takes the default of 10000. One request is one "+
				"transaction at the vault, so this is how often its primary "+
				"waits for its standby", c.Extract.VaultWindow)
	}
	switch c.Source.Encoding {
	case "", "ebcdic", "ascii":
	default:
		return fmt.Errorf("source.encoding %q invalid (ebcdic|ascii)", c.Source.Encoding)
	}
	seenMirror := map[string]bool{}
	for i, m := range c.Destination.Mirrors {
		m = strings.TrimSpace(m)
		if m == "" {
			return fmt.Errorf("destination.mirrors[%d] is empty", i)
		}
		key := strings.TrimSuffix(m, "/")
		if key == strings.TrimSuffix(strings.TrimSpace(c.Destination.LandedPrefix), "/") {
			return fmt.Errorf(
				"destination.mirrors[%d] %q is the landed prefix: two writers "+
					"would race for one object", i, m)
		}
		if seenMirror[key] {
			return fmt.Errorf("destination.mirrors[%d] %q is named twice", i, m)
		}
		seenMirror[key] = true
	}
	seenAlso := map[string]bool{}
	for i, a := range c.Destination.CatalogsAlso {
		name := strings.TrimSpace(a.Name)
		if name == "" {
			return fmt.Errorf("destination.catalogs_also[%d] has no name", i)
		}
		if seenAlso[name] {
			return fmt.Errorf("destination.catalogs_also[%d] %q is named twice", i, name)
		}
		seenAlso[name] = true
		if strings.TrimSpace(a.Catalog.URI) == "" && strings.TrimSpace(a.Catalog.Provider) != "path" {
			return fmt.Errorf("destination.catalogs_also[%d] %q needs catalog.uri", i, name)
		}
		mirror := strings.TrimSuffix(strings.TrimSpace(a.Mirror), "/")
		if mirror == "" {
			return fmt.Errorf("destination.catalogs_also[%d] %q needs mirror: the copy of the files it commits", i, name)
		}
		// @table is the one mirror that is not a location the run wrote to:
		// it says this catalog decides where its own files go, and the load
		// lands them under the table's own location. A Unity Catalog managed
		// table is why it exists — Unity assigns the storage location and its
		// REST endpoint accepts writes nowhere else, so the contract cannot
		// name a prefix for one and must not be made to invent a mirror it
		// would then have to keep in step.
		if !TableRelativeMirror(mirror) && !seenMirror[mirror] {
			return fmt.Errorf(
				"destination.catalogs_also[%d] %q reads mirror %q, which is not one of "+
					"destination.mirrors: a catalog can only be told about files that were written",
				i, name, a.Mirror)
		}
		if len(c.Destination.Mirrors) > 0 && c.Source.Kind == "sql" {
			// Left as a note rather than a refusal: the SQL extract mirrors
			// as the unload does; both go through the same sink.
		}
	}
	switch c.Source.RecordFormat {
	case "", "fixed", "rdw", "bdw":
	default:
		return fmt.Errorf(
			"source.record_format %q invalid (fixed|rdw|bdw). It is how records "+
				"are framed, independent of source.encoding", c.Source.RecordFormat)
	}
	// Splitting needs arithmetic boundaries. RDW and BDW carry their length in
	// the record, so a range cannot be found without scanning for it.
	if c.Extract.DecodeWorkers > 1 && c.Source.RecordFormat != "" &&
		c.Source.RecordFormat != "fixed" {
		return fmt.Errorf(
			"extract.decode_workers needs source.record_format fixed, got %q: a "+
				"variable-length record has to be found before it can be split",
			c.Source.RecordFormat)
	}
	switch c.Source.AsciiCharset {
	case "", "ascii", "latin1", "windows-1252":
	default:
		return fmt.Errorf("source.ascii_charset %q invalid "+
			"(ascii|latin1|windows-1252)", c.Source.AsciiCharset)
	}
	switch c.Destination.SchemaEvolution {
	case "", "none", "add", "force":
	default:
		return fmt.Errorf(
			"destination.schema_evolution %q invalid (none|add|force). "+
				"none refuses when the table is behind the file, add appends the "+
				"missing columns, force also permits changes that can invalidate "+
				"existing readers", c.Destination.SchemaEvolution)
	}
	switch c.Extract.SplitStrategy {
	case "", "range", "ntile", "pagination":
	default:
		return fmt.Errorf(
			"extract.split_strategy %q invalid (range|ntile|pagination, or omit "+
				"it and let the extractor choose)", c.Extract.SplitStrategy)
	}
	// A parallel read is divided by a column; without one, this passed
	// authoring and died in the extractor's argv builder, which passed an
	// empty -partition-column after extract configuration was already done.
	if c.Extract.Parallel > 1 && c.Extract.PartitionColumn == "" {
		return fmt.Errorf(
			"extract.parallel %d requires extract.partition_column: a parallel "+
				"read is divided by a column's values, and there is nothing to "+
				"divide by", c.Extract.Parallel)
	}
	if c.Destination.Table == "" || c.Destination.Catalog.URI == "" {
		return fmt.Errorf("destination requires catalog.uri and table")
	}
	// Present is not the same as usable. Both of these were checked only for
	// emptiness, so a contract naming a table with no namespace and a catalog
	// URI that was really a table name validated clean and then failed on the
	// first catalog call — after review, after commit, at run time, which is the
	// worst place to learn it. Authoring is where someone is still looking.
	if ns, name, ok := strings.Cut(c.Destination.Table, "."); !ok ||
		strings.TrimSpace(ns) == "" || strings.TrimSpace(name) == "" {
		return fmt.Errorf(
			"destination.table %q needs a namespace: namespace.table",
			c.Destination.Table)
	}
	// Unity names things in three parts, and its column tags in four:
	// catalog.schema.table.column. A two-part table leaves the catalog to be
	// guessed, and a guess tags a column in whichever catalog happens to have
	// a schema and table of that name — a mis-tag is worse than a refusal,
	// because the mask or row filter bound to it then protects the wrong data
	// while appearing to work. artio-load refuses to guess, but it refuses at
	// tagging time, which is after the rows have landed. This is the same
	// refusal while somebody is still looking at the contract.
	if unityDestination(c) && !threePart(c.Destination.Table) {
		return fmt.Errorf(
			"destination.table %q needs three parts for a unity catalog "+
				"(catalog.schema.table): Unity identifies a column as "+
				"catalog.schema.table.column, and the classification's column tags "+
				"cannot be written against a name that leaves the catalog out",
			c.Destination.Table)
	}
	switch c.Destination.Catalog.Provider {
	case "rest", "polaris", "unity":
		// These are addressed over HTTP. Glue and hive take a region or a
		// metastore address instead, path is a filesystem location, and
		// biglake has one endpoint the loader knows, so none of those is
		// required to look like a URL.
		u, err := url.Parse(c.Destination.Catalog.URI)
		if err != nil || u.Scheme == "" || u.Host == "" {
			return fmt.Errorf(
				"destination.catalog.uri %q is not a URL (expected e.g. "+
					"https://catalog.example.com) for the %s catalog",
				c.Destination.Catalog.URI, c.Destination.Catalog.Provider)
		}
	}
	if c.Destination.Catalog.Type != "" && c.Destination.Catalog.Provider != "" &&
		c.Destination.Catalog.Type != c.Destination.Catalog.Provider {
		return fmt.Errorf("destination.catalog.type and provider conflict")
	}
	switch c.Destination.Format {
	case "iceberg":
		switch c.Destination.Catalog.Provider {
		case "rest", "polaris", "unity", "glue", "biglake", "sql", "hive":
		default:
			return fmt.Errorf("catalog provider %q does not support iceberg", c.Destination.Catalog.Provider)
		}
	case "delta":
		if !caps.Delta {
			return fmt.Errorf(
				"destination.format %q is not supported by this build: the "+
					"delta writer needs delta-go, which is not yet mature enough "+
					"to stand behind, and cannot share a binary with the Iceberg "+
					"path. Use destination.format iceberg, or a toolchain built "+
					"with delta enabled and validated against it", c.Destination.Format)
		}
		switch c.Destination.Catalog.Provider {
		case "path", "unity":
		default:
			return fmt.Errorf("destination.format %q invalid (iceberg|delta)", c.Destination.Format)
		}
	default:
		return fmt.Errorf("destination.format %q invalid (iceberg|delta)", c.Destination.Format)
	}
	// Append needs somewhere for the files to land, and the runner has always
	// insisted on it — but only once the extract had already run, so the way to
	// discover it was to read the whole source and then be told no. It is a
	// property of the contract and is knowable while it is being written.
	if (c.Destination.Load.Mode == "append" || c.Destination.Load.Mode == "snapshot") && c.Destination.LandedPrefix == "" {
		return fmt.Errorf(
			"load mode %s requires destination.landed_prefix: it is where "+
				"the files land before they are committed to the table", c.Destination.Load.Mode)
	}
	// Append commits files that are already sitting at landed_prefix, which is
	// where a transfer step puts them. extract-ingest has no transfer step and
	// writes to the run directory, so the loader looks in an empty place and
	// the run dies after reading the whole source.
	//
	// Effective flow, not the declared field: Run.Flow is empty whenever a
	// contract does not name one, which is how this pairing used to slip past.
	if (c.Destination.Load.Mode == "append" || c.Destination.Load.Mode == "snapshot") && c.Flow() == FlowExtractIngest {
		return fmt.Errorf("load mode %s cannot be used with flow extract-ingest: it "+
			"commits files already landed at destination.landed_prefix, and "+
			"extract-ingest never puts them there. Use load mode upsert, or "+
			"a flow that lands files (extract-transfer-ingest, direct-ingest)",
			c.Destination.Load.Mode)
	}
	switch m := c.Destination.Load.Mode; m {
	case "append":
	case "snapshot":
		// A full daily snapshot: the table is partitioned by one column and
		// every run replaces the partition it is for. The column is almost
		// always an added one — business_date from the control file — so
		// that the run's value is one value.
		pb := strings.TrimSpace(c.Destination.Load.PartitionBy)
		if pb == "" {
			return fmt.Errorf("load mode snapshot requires load.partition_by: the column the table is partitioned by, usually an added business_date")
		}
		if !c.knownColumns()[pb] {
			return fmt.Errorf("load.partition_by %q is not a schema field or an added column", pb)
		}
		for _, a := range c.Schema.Added {
			if a.Name == pb && a.Type != "date" && a.Type != "string" && a.Type != "long" {
				return fmt.Errorf("load.partition_by %q is an added column of type %s; a snapshot partitions by a date, string or long", pb, a.Type)
			}
		}
		if _, err := (RunValues{StartedAt: time.Unix(0, 0)}).Resolve(c.SnapshotPartitionValue()); err != nil {
			return fmt.Errorf("load.partition_value: %w", err)
		}
	case "upsert":
		if len(c.Destination.Load.Keys) == 0 {
			return fmt.Errorf("load mode upsert requires keys")
		}
	case "scd2":
		// Refused at author time, not at the ingest step after a full extract.
		// artio-load has no scd2 mode, and closing that gap needs the target's
		// history — a second pass. See docs/design-decisions.md.
		return fmt.Errorf(
			"load mode scd2 is not implemented: artio-load has no scd2 mode, so " +
				"this contract would extract the whole source and then stop at " +
				"the ingest step. SCD2 needs the target's history — read back or " +
				"computed there — which is a second pass this platform does not " +
				"make. Use upsert for current state, or append for an immutable " +
				"log")
	default:
		return fmt.Errorf("load.mode %q invalid (append|upsert)", m)
	}
	if c.Destination.Format == "delta" && c.Destination.Load.Mode != "append" {
		return fmt.Errorf("delta currently supports append load mode only")
	}
	switch c.Policy.SchemaCheck {
	case "fingerprint", "names":
	default:
		return fmt.Errorf("policy.schema_check %q invalid (fingerprint|names)", c.Policy.SchemaCheck)
	}
	for i, r := range c.DQ.Rules {
		if !validChecks[r.Check] {
			return fmt.Errorf("dq rule %d: unknown check %q", i, r.Check)
		}
		if r.OnFail != "fail" && r.OnFail != "warn" {
			return fmt.Errorf("dq rule %d: on_fail %q invalid (fail|warn)", i, r.OnFail)
		}
	}
	if f := c.Run.Flow; f != "" {
		switch f {
		case FlowExtractIngest, FlowExtractTransferIngest, FlowTransferIngest, FlowIngestOnly,
			FlowDirectIngest, "direct", "ingest":
		default:
			return fmt.Errorf("run.flow %q invalid", f)
		}
	}
	flow := c.Flow()
	if flow == FlowExtractTransferIngest || flow == FlowTransferIngest {
		if c.Transfer == nil {
			return fmt.Errorf("run.flow %s requires transfer configuration", flow)
		}
		if c.Transfer.Provider == "" || c.Transfer.Bucket == "" || c.Transfer.DestPath == "" {
			return fmt.Errorf("transfer requires provider, bucket and dest_path")
		}
	}
	if c.Source.Kind == "kafka" && flow != FlowDirectIngest {
		return fmt.Errorf(
			"source kind kafka supports flow direct-ingest only, got %s: a topic "+
				"is read and pushed, and staging it through object storage would "+
				"add a copy for no gain", flow)
	}
	if (flow == FlowTransferIngest || flow == FlowIngestOnly) && c.Source.Kind != "files" {
		return fmt.Errorf("run.flow %s requires source.kind files", flow)
	}
	if (flow == FlowExtractIngest || flow == FlowExtractTransferIngest) &&
		c.Source.Kind == "files" && c.Source.Format == "" {
		// A files source with a format is extractable — the converter reads it
		// and writes Parquet. Without one there is genuinely nothing to
		// extract, which is what this rule was written for.
		return fmt.Errorf(
			"run.flow %s on a files source requires source.format (csv|jsonl|avro); "+
				"a Parquet file has nothing to convert and wants direct-ingest", flow)
	}
	refs := append([]string{c.Source.DSNRef, c.Source.BrokersRef}, c.Destination.Catalog.propertyRefs()...)
	for _, a := range c.Destination.CatalogsAlso {
		refs = append(refs, a.Catalog.propertyRefs()...)
	}
	if c.Transfer != nil {
		refs = append(refs, c.Transfer.AuthRef)
	}
	for _, ref := range refs {
		if ref == "" {
			continue
		}
		if _, err := secrets.Parse(ref); err != nil {
			return fmt.Errorf("ref %q must be a credential reference: one of %s: (a value belongs in the backend, never in the contract)",
				ref, strings.Join(secrets.Schemes, ":, "))
		}
	}
	return nil
}

func validateLineageRef(path string, ref LineageRef) error {
	if (ref.Namespace == "") != (ref.Name == "") {
		return fmt.Errorf("%s requires both namespace and name", path)
	}
	return nil
}

// Flow returns the effective flow (explicit or inferred).
func (c *Contract) Flow() string {
	switch c.Run.Flow {
	case "direct":
		return FlowExtractIngest
	case "ingest":
		return FlowIngestOnly
	case FlowExtractIngest, FlowExtractTransferIngest, FlowTransferIngest,
		FlowIngestOnly, FlowDirectIngest:
		return c.Run.Flow
	}
	// Nothing declared: write straight to the destination. Staging is opt-in —
	// on one host it is a full extra write and read to hand bytes between two
	// processes. See docs/design-decisions.md.
	if c.Source.Kind == "files" {
		// A file with a declared format needs converting, which is an extract.
		switch c.Source.Format {
		case "csv", "jsonl", "avro":
			if c.Transfer != nil {
				return FlowExtractTransferIngest
			}
			return FlowDirectIngest
		}
		if c.Transfer != nil {
			return FlowTransferIngest
		}
		return FlowIngestOnly
	}
	// A transfer moves the bytes elsewhere first, so it keeps the staged shape.
	if c.Transfer == nil {
		return FlowDirectIngest
	}
	return FlowExtractTransferIngest
}

// Fingerprint computes the schema fingerprint. VERBATIM port of
// artio-extract's manifest.Fingerprint — the two MUST agree byte-for-byte or
// drift detection false-positives: sha256 over json.Marshal of sorted
// [NAME_UPPER, type, "true"/"false"] triples.
func (c *Contract) Fingerprint() string {
	canon := make([][3]string, 0, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		canon = append(canon, [3]string{
			strings.ToUpper(f.Name), f.Type, fmt.Sprintf("%t", f.Nullable),
		})
	}
	sort.Slice(canon, func(i, j int) bool {
		if canon[i][0] != canon[j][0] {
			return canon[i][0] < canon[j][0]
		}
		return canon[i][1] < canon[j][1]
	})
	blob, _ := json.Marshal(canon)
	sum := sha256.Sum256(blob)
	return "sha256:" + hex.EncodeToString(sum[:])
}

// targetNamePattern is what a destination column may be called. Deliberately
// narrower than what Iceberg permits: a name outside this set survives Iceberg
// but needs quoting in every SQL engine that later reads the table, and the one
// who discovers that is a analyst at a query prompt months from now, not the
// person typing the alias.
var targetNamePattern = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// WrittenFields are the fields that reach the destination.
func (c *Contract) WrittenFields() []Field {
	out := make([]Field, 0, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		if !f.Skip {
			out = append(out, f)
		}
	}
	return out
}

// knownColumns is every column name this contract itself defines: source
// names, target aliases, added columns. References elsewhere in the contract
// are checked against it.
func (c *Contract) knownColumns() map[string]bool {
	names := make(map[string]bool, len(c.Schema.Fields)*2)
	for _, f := range c.Schema.Fields {
		names[f.Name] = true
		if f.Target != "" {
			names[f.Target] = true
		}
	}
	for _, a := range c.Schema.Added {
		names[a.Name] = true
	}
	return names
}

// validateColumnReferences rejects a contract that names columns the schema
// does not define — load keys, watermark, partition, tokenization, SCD2
// timestamps, DQ rules.
//
// Every one of these used to pass authoring and fail in the engine, mid-run:
// a typo'd key died at ingest with "key column not in batch", a typo'd
// watermark degraded an incremental extract after transfer config and vault
// setup had already been engaged. The engine still catches whatever slips
// past (the schema can change between authoring and running), but a name the
// schema never contained is knowable here, and authoring is where someone is
// still looking.
func (c *Contract) validateColumnReferences() error {
	known := c.knownColumns()
	missing := func(where, col string) error {
		return fmt.Errorf("%s names column %q, which schema.fields does not define", where, col)
	}

	for _, k := range c.Destination.Load.Keys {
		if !known[k] {
			return missing("load.keys", k)
		}
	}
	if c.Extract.WatermarkColumn != "" && !known[c.Extract.WatermarkColumn] {
		return missing("extract.watermark_column", c.Extract.WatermarkColumn)
	}
	if c.Extract.PartitionColumn != "" && !known[c.Extract.PartitionColumn] {
		return missing("extract.partition_column", c.Extract.PartitionColumn)
	}
	if t := c.Tokenization; t != nil {
		for _, col := range t.Columns {
			if !known[col.Name] {
				return missing("tokenization.columns", col.Name)
			}
		}
	}
	if s := c.Destination.Load.SCD2; s != nil {
		// effective_to_column and current_flag_column are deliberately NOT
		// checked: they name destination columns the loader writes itself
		// (EFFECTIVE_TO is defaulted exactly because nobody sources it), so
		// their absence from schema.fields is the ordinary case.
		if s.EffectiveFrom != "" && !known[s.EffectiveFrom] {
			return missing("load.scd2.effective_from", s.EffectiveFrom)
		}
		for _, col := range s.TrackColumns {
			if !known[col] {
				return missing("load.scd2.track_columns", col)
			}
		}
	}
	for i, r := range c.DQ.Rules {
		if r.Column != "" && !known[r.Column] {
			return fmt.Errorf("dq rule %d (%s) names column %q, which schema.fields does not define",
				i, r.Check, r.Column)
		}
		for _, col := range r.Columns {
			if !known[col] {
				return fmt.Errorf("dq rule %d (%s) names column %q, which schema.fields does not define",
					i, r.Check, col)
			}
		}
	}
	return nil
}

// validateSkips rejects skipping a column something else in the contract needs.
//
// Every one of these is silent at author time. The tokenization case is the one
// that matters most and reads most innocently: dropping a column classified as
// PCI looks like data minimisation, and it is — but the contract still declares
// that the column is protected, so the evidence bundle and the lineage facet go
// on asserting a control over a column that is not there. Better to make the
// author delete the classification too, and mean it.
func (c *Contract) validateSkips() error {
	skipped := map[string]bool{}
	any := false
	for _, f := range c.Schema.Fields {
		if f.Skip {
			skipped[f.Name] = true
			any = true
		}
	}
	if !any {
		return nil
	}
	if len(skipped) == len(c.Schema.Fields) {
		return fmt.Errorf("every column is skipped; the destination would have no columns")
	}

	if c.Tokenization != nil {
		for _, col := range c.Tokenization.Columns {
			if skipped[col.Name] {
				return fmt.Errorf(
					"column %q is skipped but still declared in tokenization as %s/%s; "+
						"remove the classification too, or the contract keeps asserting a "+
						"control over a column it does not write",
					col.Name, col.Class, col.Mode)
			}
		}
	}
	for _, k := range c.Destination.Load.Keys {
		if skipped[k] {
			return fmt.Errorf("column %q is skipped but is a %s key; the merge would have nothing to match on",
				k, c.Destination.Load.Mode)
		}
	}
	if skipped[c.Extract.WatermarkColumn] {
		return fmt.Errorf("column %q is skipped but is the watermark column", c.Extract.WatermarkColumn)
	}
	if skipped[c.Extract.PartitionColumn] {
		return fmt.Errorf("column %q is skipped but is the partition column", c.Extract.PartitionColumn)
	}
	for _, r := range c.DQ.Rules {
		if r.Column != "" && skipped[r.Column] {
			return fmt.Errorf("column %q is skipped but DQ rule %q checks it", r.Column, r.Check)
		}
		for _, col := range r.Columns {
			if skipped[col] {
				return fmt.Errorf("column %q is skipped but DQ rule %q checks it", col, r.Check)
			}
		}
	}

	// Same constraint as an alias, for the same reason: the file-source flows
	// add the source files to the table without opening them, so a column
	// cannot be left out of them.
	switch c.Flow() {
	case FlowIngestOnly, FlowTransferIngest:
		return fmt.Errorf(
			"schema.fields[].skip is set, but flow %q has no step that writes the "+
				"data: the source files are added to the table as-is, so a column "+
				"cannot be left out of them", c.Flow())
	}
	return nil
}

// validateTargetNames checks the destination-side names an alias produces.
//
// Two columns arriving at the same destination name is the failure worth
// catching here: it is silent at author time, and at run time it either drops a
// column or corrupts one, depending on which write path gets there first.
func (c *Contract) validateTargetNames() error {
	seen := make(map[string]string, len(c.Schema.Fields))
	aliased := false
	for _, f := range c.Schema.Fields {
		if f.Skip {
			continue // no destination column, so nothing to collide with
		}
		if f.Target != "" {
			aliased = true
		}
		if f.Target != "" && !targetNamePattern.MatchString(f.Target) {
			return fmt.Errorf(
				"schema.fields[%s].target %q is not a plain identifier: "+
					"letters, digits and underscore, not starting with a digit",
				f.Name, f.Target)
		}
		// Case-insensitively, because the destinations differ on whether they
		// fold case and the contract should not depend on which one is wired.
		key := strings.ToUpper(f.TargetName())
		if prior, dup := seen[key]; dup {
			return fmt.Errorf(
				"schema.fields %q and %q both target column %q; "+
					"two source columns cannot land in one destination column",
				prior, f.Name, f.TargetName())
		}
		seen[key] = f.Name
	}

	// A rename can only be applied by something that writes the data. The
	// extract flows have such a step; the file-source flows do not — artio-load
	// appends the source files as Iceberg metadata without ever opening them,
	// so the columns keep whatever names the files already carry.
	//
	// Rejecting is the point. An alias that is quietly ignored is worse than one
	// that is refused: the contract says the column is called `customer_id`, the
	// table says `CUST-ID`, and nobody finds out until a query returns nothing.
	if aliased {
		switch c.Flow() {
		case FlowIngestOnly, FlowTransferIngest:
			return fmt.Errorf(
				"schema.fields[].target is set, but flow %q has no step that writes "+
					"the data: the source files are added to the table as-is, so their "+
					"column names cannot be changed. Rename at the source, or use an "+
					"extract flow", c.Flow())
		}
	}
	return nil
}

// NameSet returns upper-cased field names (schema_check: names mode).
func (c *Contract) NameSet() map[string]bool {
	out := make(map[string]bool, len(c.Schema.Fields))
	for _, f := range c.Schema.Fields {
		out[strings.ToUpper(f.Name)] = true
	}
	return out
}

// The process's secret resolver: every backend the environment configures
// (VAULT_ADDR, AWS_REGION, AZURE_*), plus env: and file:. A run may supply
// its own through runner.Options.
var (
	resolverMu sync.Mutex
	resolver   *secrets.Resolver
)

// Resolver returns the process's secret resolver, built from the
// environment on first use.
func Resolver() *secrets.Resolver {
	resolverMu.Lock()
	defer resolverMu.Unlock()
	if resolver == nil {
		resolver = secrets.FromEnv()
	}
	return resolver
}

// SetResolver replaces the process's resolver; tests and the runner use it.
func SetResolver(r *secrets.Resolver) {
	resolverMu.Lock()
	resolver = r
	resolverMu.Unlock()
}

// ResolveSecret resolves a reference to its current value and, when the
// backend keeps one, the previous version — which a tool opening a
// connection can fall back to across a rotation. An empty reference
// resolves to an empty secret.
func ResolveSecret(ctx context.Context, ref string) (secrets.Secret, error) {
	if ref == "" {
		return secrets.Secret{}, nil
	}
	return Resolver().Resolve(ctx, ref)
}

// ResolveRef resolves a reference to its current value.
func ResolveRef(ref string) (string, error) {
	s, err := ResolveSecret(context.Background(), ref)
	return s.Value, err
}

// validateDirect checks what direct-ingest needs to be safe.
//
// Writing extract's output into the table's own data location means the file is
// live the moment it is committed and cannot be quietly re-staged, so the
// conditions are checked before anything is written rather than discovered
// half way through.
func (c *Contract) validateDirect() error {
	if c.Flow() != FlowDirectIngest {
		return nil
	}
	if c.Destination.LandedPrefix == "" {
		// An author upgrading has no other way to know the default moved.
		hint := ""
		if c.Run.Flow == "" {
			hint = " (direct-ingest is the default; set run.flow: extract-ingest " +
				"to keep staging through the run directory)"
		}
		return fmt.Errorf(
			"flow direct-ingest requires destination.landed_prefix: it is where the "+
				"extract writes, and committing by reference means the files have to "+
				"already be somewhere the table can read them%s", hint)
	}
	// Every source kind is welcome here. direct-ingest is the one flow: the
	// platform runs where the data is, writes Parquet at the destination
	// prefix, and commits it by reference. A database is read; a CSV is
	// converted; a Parquet file is copied. What differs is how the bytes are
	// produced, not what happens to them afterwards — and restricting this to
	// the sources that "extract" left file sources with no append path at all.
	// Load modes are checked in one place, for every flow. A second check here
	// only ever produced an earlier refusal that said less.
	return nil
}

// builtinKinds are read by artio-extract's own paths; every other kind names
// a connector compiled into artio-extract (artio-extract connect -kinds).
var builtinKinds = map[string]bool{"sql": true, "unload": true, "files": true, "kafka": true}

var connectorKind = regexp.MustCompile(`^[a-z][a-z0-9_-]*$`)

// IsConnector reports whether kind names a connector rather than one of the
// built-in source kinds. Whether that connector is in the build is
// artio-extract's to say, when the run starts: this side only knows its name.
func IsConnector(kind string) bool {
	return !builtinKinds[kind] && connectorKind.MatchString(kind)
}

// validateConnector holds a connector source to what a connector can do. It
// reads a table or a query, whole, through one Source: it has no partitions
// to read in parallel and no predicate to push down, so a watermark would be
// a promise of incremental reads the run could not keep.
func (c *Contract) validateConnector() error {
	if (c.Source.Table == "") == (c.Source.Query == "") {
		return fmt.Errorf("source kind %s requires exactly one of table or query", c.Source.Kind)
	}
	if c.Source.Engine != "" {
		return fmt.Errorf("source.engine is for kind sql; a %s source is read by its connector", c.Source.Kind)
	}
	switch c.Source.Contract {
	case "", "v1", "v2":
	default:
		return fmt.Errorf("source.contract %q invalid (v1|v2)", c.Source.Contract)
	}
	if c.Extract.WatermarkColumn != "" && c.Source.Contract != "v2" {
		return fmt.Errorf("extract.watermark_column on a %s source: under connector contract v1 a connector reads "+
			"its table or query whole (v1 has no predicate to push down), so each run merges a full read; "+
			"set source.contract: v2 (experimental) for a watermark, or put the predicate in source.query "+
			"with ${run.*} values", c.Source.Kind)
	}
	if c.Extract.Parallel > 1 {
		return fmt.Errorf("extract.parallel on a %s source: a connector is read through one source, in order "+
			"(under source.contract v2 the connector's own splits are read ahead without it)", c.Source.Kind)
	}
	if len(c.Destination.Mirrors) > 0 {
		return fmt.Errorf("destination.mirrors on a %s source is not supported yet", c.Source.Kind)
	}
	for k := range c.Source.Options {
		if strings.EqualFold(k, "password") || strings.EqualFold(k, "secret") || strings.EqualFold(k, "token") {
			return fmt.Errorf("source.options.%s: a credential belongs in dsn_ref (vault:, env:, file:), never in the contract", k)
		}
	}
	return nil
}
