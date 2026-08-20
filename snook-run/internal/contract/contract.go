// Package contract defines the per-JOB pipeline contract: source, schema,
// load semantics, DQ rules, policy. Contracts are YAML files in git;
// everything needed during every runtime lives here, per-run outcomes
// live in manifests.
package contract

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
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
	// snook-extract from the writer's own schema — Type above is a SOURCE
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
// own — snook-load checks names and says as much — so a plausible-looking type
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
	Kind     string `yaml:"kind"`   // sql | unload | files | kafka
	Engine   string `yaml:"engine"` // sql kind
	DSNRef   string `yaml:"dsn_ref"`
	Table    string `yaml:"table"`
	Query    string `yaml:"query"`
	Loadcard string `yaml:"loadcard"` // unload kind: DB2 LOAD control card
	Copybook string `yaml:"copybook"` // unload kind: COBOL copybook (alternative)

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
	Path         string `yaml:"path"` // files kind
	// Stream sources. Brokers is an address, not a credential, so unlike
	// dsn_ref it is written plainly; a topic is what a table is to a database.
	Brokers string `yaml:"brokers"`
	Topic   string `yaml:"topic"`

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

	// DecodeWorkers is how many record ranges are decoded at the same time.
	// Zero or one reads the file on a single core.
	//
	// Fixed-length records only, where a boundary is arithmetic and nothing has
	// to be scanned to find it. Measured on 50M records of a hundred-field
	// copybook, on twelve cores: one worker took 1056s at 1.96 cores of twelve,
	// eight took 258s at 9.33 — 4.1x. Twelve was no better than eight and spent
	// 12% more CPU.
	//
	// Eight is where it stopped paying on twelve cores, which is a fact about
	// that machine rather than about this setting. On a host with more cores the
	// right number is higher; what carries over is that the curve has a knee
	// short of the core count, not where the knee was.
	//
	// It belongs beside ShardBytes rather than in an environment variable for
	// the same reason: the job runs on somebody else's mainframe LPAR or
	// database host, so how many of its cores we take is the operator's
	// decision and has to be visible to whoever reviews the contract.
	//
	// It composes with ShardBytes rather than competing: that one sets how
	// large a piece is, this one how many are decoded at once, and only this
	// many outputs are ever open. Together they hold residency flat — 5M, 10M
	// and 20M rows all peak within 14MiB of each other.
	DecodeWorkers int `yaml:"decode_workers,omitempty"`

	// BatchRows is how many records are decoded before the batch is handed on.
	// Zero means the engine's default of 8192.
	//
	// It is the unit every later stage works in. The tokenize stage protects a
	// batch at a time, and a vault-token column turns each batch into requests,
	// so this decides how much work one round trip carries.
	//
	// Raising it is a memory trade and the numbers are not linear: measured on
	// the resolve path, 32768 was 13% faster than the default for 2.1x the
	// resident memory, and 100000 was no faster than 32768 for 6.1x. A hundred
	// thousand rows of a hundred columns is 2.5GB across eight decode workers,
	// which spends the whole of what ShardBytes was set to save.
	//
	// That 100k lost on a host with little headroom to spend. A batch is held
	// once per decode worker, so what this costs is set by the memory available
	// and what it buys is fewer round trips — a curve with a knee. Where the
	// knee sits moves with the machine; that there is one does not.
	BatchRows int `yaml:"batch_rows,omitempty"`

	// VaultWindow is the most values carried by one tokenize request. Zero
	// means the engine's default of 10000.
	//
	// The fourth budget, and the one that had no name. One request is one
	// transaction at the vault, and one transaction is one synchronous
	// replication round trip, so this is the commit granularity of the whole
	// assign path — how often the vault's primary stops to wait for its
	// standby.
	//
	// The default is 10000 because §4.1 suggests it, not because the engine
	// enforces it: the endpoint bounds a request body by bytes, 64MiB against a
	// PAN of about twenty characters. Note that the client divides a batch to
	// use VaultConcurrency, so the request that actually arrives is the smaller
	// of this and the batch split — 8192 rows at concurrency 4 is four requests
	// of 2048, not one of 8192.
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
	Mode string   `yaml:"mode"` // append | upsert | scd2
	Keys []string `yaml:"keys"`
	SCD2 *SCD2    `yaml:"scd2"`
}

type Catalog struct {
	Provider string `yaml:"provider"`
	Type     string `yaml:"type"` // deprecated alias for provider
	URI      string `yaml:"uri"`
	PropsRef string `yaml:"props_ref"`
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
	// it names the columns snook-custody handles and how. See tokenization.go.
	Tokenization *Tokenization `yaml:"tokenization"`
	DQ           DQ            `yaml:"dq"`
	Run          RunSpec       `yaml:"run"`
}

// Load reads, defaults, and validates a contract file.
func Load(path string) (*Contract, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c Contract
	if err := yaml.Unmarshal(b, &c); err != nil {
		return nil, fmt.Errorf("parse contract %s: %w", path, err)
	}
	c.applyDefaults()
	if err := c.Validate(); err != nil {
		return nil, fmt.Errorf("contract %s: %w", path, err)
	}
	return &c, nil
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
	}
	if c.Destination.Format == "" {
		c.Destination.Format = "iceberg"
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

func (c *Contract) Validate() error {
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
		if c.Source.Brokers == "" {
			return fmt.Errorf("source kind kafka requires brokers")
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
		return fmt.Errorf(
			"source.kind %q invalid (sql|unload|files|kafka)", c.Source.Kind)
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
	switch c.Destination.Catalog.Provider {
	case "rest", "polaris", "unity":
		// These are addressed over HTTP. Glue and hive take a region or a
		// metastore address instead, and path is a filesystem location, so
		// none of those is required to look like a URL.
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
		case "rest", "polaris", "unity", "glue", "sql", "hive":
		default:
			return fmt.Errorf("catalog provider %q does not support iceberg", c.Destination.Catalog.Provider)
		}
	case "delta":
		switch c.Destination.Catalog.Provider {
		case "path", "unity":
		default:
			return fmt.Errorf("catalog provider %q does not support delta", c.Destination.Catalog.Provider)
		}
	default:
		return fmt.Errorf("destination.format %q invalid (iceberg|delta)", c.Destination.Format)
	}
	// Append needs somewhere for the files to land, and the runner has always
	// insisted on it — but only once the extract had already run, so the way to
	// discover it was to read the whole source and then be told no. It is a
	// property of the contract and is knowable while it is being written.
	if c.Destination.Load.Mode == "append" && c.Destination.LandedPrefix == "" {
		return fmt.Errorf(
			"load mode append requires destination.landed_prefix: it is where " +
				"the files land before they are committed to the table")
	}
	// Append commits files that are already sitting at landed_prefix, which is
	// where a transfer step puts them. extract-ingest has no transfer step and
	// writes to the run directory, so the loader looks in an empty place and
	// the run dies after reading the whole source.
	//
	// Checked against the effective flow rather than the declared one, which is
	// the difference between catching this and not. The field is empty whenever
	// a contract does not name a flow, so a scaffolded contract that inferred
	// extract-ingest and asked for append walked straight past the guard that
	// exists to stop it — and then read 50M rows before the loader looked in an
	// empty directory. Staging is opt-in now, so reaching this means somebody
	// asked for both.
	if c.Destination.Load.Mode == "append" && c.Flow() == FlowExtractIngest {
		return fmt.Errorf(
			"load mode append cannot be used with flow extract-ingest: append " +
				"commits files already landed at destination.landed_prefix, and " +
				"extract-ingest never puts them there. Use load mode upsert, or " +
				"a flow that lands files (extract-transfer-ingest, direct-ingest)")
	}
	switch m := c.Destination.Load.Mode; m {
	case "append":
	case "upsert":
		if len(c.Destination.Load.Keys) == 0 {
			return fmt.Errorf("load mode upsert requires keys")
		}
	case "scd2":
		// Refused here rather than at the ingest step, which is where it used
		// to be refused — after the extract had read the whole source. An scd2
		// contract validated, ran for as long as the source took, and then
		// stopped on "designed but not yet built". It could not have succeeded
		// for any input, so every second of that was spent to reach a refusal
		// that was knowable while the contract was being written.
		//
		// And it is not a small gap to close. SCD2 needs the history: either
		// the run reads the target to find what changed, or the target computes
		// the delta itself. Both are a second pass over data this platform
		// deliberately reads once — the whole shape here is decode, protect,
		// write, commit by reference, with the hash taken on the way past.
		//
		// So it is refused as unbuilt rather than left authorable. The fields
		// still parse, so an existing contract loads and says why it cannot
		// run, instead of failing to load at all.
		return fmt.Errorf(
			"load mode scd2 is not implemented: snook-load has no scd2 mode, so " +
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
	refs := []string{c.Source.DSNRef, c.Destination.Catalog.PropsRef}
	if c.Transfer != nil {
		refs = append(refs, c.Transfer.AuthRef)
	}
	for _, ref := range refs {
		if ref != "" && !strings.HasPrefix(ref, "env:") &&
			!strings.HasPrefix(ref, "file:") && !strings.HasPrefix(ref, "vault:") {
			return fmt.Errorf("ref %q must start with env:, file: or vault:", ref)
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
	// Nothing declared: write straight to the destination.
	//
	// The staged shape used to be the default because it was once the only
	// shape, from when the stages ran on different machines. On one host it is
	// a full write and a full read of the whole dataset, plus a second hash
	// pass, to hand bytes between two processes that could have shared them —
	// and it pairs badly with append, since append commits files already at
	// landed_prefix and extract-ingest never puts them there.
	//
	// So staging is something a contract asks for now rather than something it
	// gets by omission. Everything the manifest buys is unchanged either way.
	//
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
	// A transfer means the bytes go somewhere else before they are committed,
	// which is the opposite of writing them at the destination, so a contract
	// that declares one keeps the staged shape.
	if c.Transfer == nil {
		return FlowDirectIngest
	}
	return FlowExtractTransferIngest
}

// Fingerprint computes the schema fingerprint. VERBATIM port of
// snook-extract's manifest.Fingerprint — the two MUST agree byte-for-byte or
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
	// extract flows have such a step; the file-source flows do not — snook-load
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

// ResolveRef resolves env:/file: refs to a value. vault: refs are passed
// through to tools that resolve them natively (snook-ship); resolving them
// here returns an error directing accordingly.
func ResolveRef(ref string) (string, error) {
	switch {
	case ref == "":
		return "", nil
	case strings.HasPrefix(ref, "env:"):
		v := os.Getenv(strings.TrimPrefix(ref, "env:"))
		if v == "" {
			return "", fmt.Errorf("ref %s: environment variable empty or unset", ref)
		}
		return v, nil
	case strings.HasPrefix(ref, "file:"):
		b, err := os.ReadFile(strings.TrimPrefix(ref, "file:"))
		if err != nil {
			return "", fmt.Errorf("ref %s: %w", ref, err)
		}
		return strings.TrimSpace(string(b)), nil
	case strings.HasPrefix(ref, "vault:"):
		return "", fmt.Errorf("ref %s: vault refs are resolved by the invoked tool, not snook-run", ref)
	default:
		return "", fmt.Errorf("ref %q: unknown scheme", ref)
	}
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
		// Say why a contract that never mentioned a flow is being told about
		// one. direct-ingest is what a contract gets by omission now, and an
		// author upgrading has no other way to know that.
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
	// No mode switch here any more. Load modes are append and upsert for every
	// flow now, checked in one place, so repeating it here could only produce a
	// second refusal saying less than the first — which is what happened: this
	// one fired earlier and reported "designed but not built" instead of what
	// to use instead.
	return nil
}
