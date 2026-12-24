// artio-extract: raw database extraction to Parquet with chain-of-custody
// manifests. See README.md.
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/datafile"
	"github.com/xogtatech/artio-ingest/artio-obs/version"
	"hash"
	"io"
	"net/url"
	"os"
	"runtime"
	"runtime/pprof"
	"sort"
	"strconv"
	"strings"
	"sync"

	"github.com/xogtatech/mainframeconv/config"
	"github.com/xogtatech/mainframeconv/convert"
	"github.com/xogtatech/mainframeconv/parquetw"
	// The fast Snappy encoder artio-decode's writer always registered.
	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"
	_ "github.com/xogtatech/mainframeconv/parquetw/fastsnappy"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/layout"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

func usage() {
	fmt.Fprintf(os.Stderr, `artio-extract — raw extraction to Parquet with manifests

Usage:
  artio-extract unload (-loadcard <file.ctl> | -copybook <file.cpy>) -data <file.dat> -out <file.parquet> [options]
  artio-extract premint -copybook <file.cpy> -data <file.dat> -tokenize <json> [options]
  artio-extract sql    -driver <postgres|mysql|sqlserver|oracle|db2> -dsn <dsn> -out <path> (-query <sql> | -from-table <t>) [-bulk]
  artio-extract sql    -driver <d> -dsn <dsn> -list-tables
  artio-extract sql    -driver <d> -dsn <dsn> -describe-keys [-schema <s>] [-from-table <t>]
  artio-extract kafka -brokers <b1,b2> -topic <t> -columns <a,b,c> -out <f.parquet>
  artio-extract connect -kind <k> (-location <l> | -query <q>) [-options <json>] -out <f.parquet>
  artio-extract connect -kinds | -kind <k> -options <json> (-list-tables | -describe-keys -schema <s> | -sample <n> ...)
  artio-extract verify -manifest <file.manifest.json> [-prev-manifest <file>]
  artio-extract verify -chain <artio-run state>/<contract>
  artio-extract verify -chain <oldest.manifest.json> <next.manifest.json> ...

unload options:
  -loadcard string      DB2 UNLOAD LOAD control card (SYSPUNCH) — a schema source
  -copybook string      COBOL copybook — the other schema source
  -data string          the UNLOAD dataset (EBCDIC binary)
  -out string           output Parquet path
  -code-page string     EBCDIC code page (default cp037)
  -table string         table label recorded in the manifest
  -prev-manifest string previous manifest path, links the hash chain
  -manifest string      manifest output path (default: <out>.manifest.json)
`)
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	// ARTIO_CPUPROFILE, not a flag: this process is usually started by
	// artio-run rather than by a person, and an environment variable reaches
	// it without the contract or the runner having to carry a profiling
	// option. Empty means no profile, which is every run but an investigation.
	stopProfile := func() {}
	if path := os.Getenv("ARTIO_CPUPROFILE"); path != "" {
		f, err := os.Create(path) // #nosec G304 G703 -- path is the ARTIO_CPUPROFILE env var, set by whoever starts the process to investigate it; receives a CPU profile only
		if err != nil {
			fmt.Fprintf(os.Stderr, "cpuprofile: %v\n", err)
			os.Exit(2)
		}
		if err := pprof.StartCPUProfile(f); err != nil {
			fmt.Fprintf(os.Stderr, "cpuprofile: %v\n", err)
			os.Exit(2)
		}
		stopProfile = func() {
			pprof.StopCPUProfile()
			_ = f.Close()
		}
	}
	// ARTIO_BLOCKPROFILE and ARTIO_MUTEXPROFILE, for the opposite question to
	// the one a CPU profile answers.
	//
	// A CPU profile samples what is running. An extract that is waiting on two
	// vault services is not running: on 112 cores it used 1.43 of them with one
	// runnable thread, so a CPU profile of it is a profile of almost nothing.
	// These two say where goroutines *park* — which channel, which lock, which
	// round trip — which is the only way to find a serialisation that is not
	// visible in the source.
	//
	// Both carry a sampling rate: 1 means every event, which is what an
	// investigation wants and what a production run must never pay for.
	stopBlock := func() {}
	if path := os.Getenv("ARTIO_BLOCKPROFILE"); path != "" {
		rate := 1
		if v := os.Getenv("ARTIO_BLOCKPROFILE_RATE"); v != "" {
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				rate = n
			}
		}
		runtime.SetBlockProfileRate(rate)
		stopBlock = func() {
			f, err := os.Create(path) // #nosec G304 G703 -- path is the ARTIO_BLOCKPROFILE env var, set by whoever starts the process to investigate it; receives a block profile only
			if err != nil {
				fmt.Fprintf(os.Stderr, "blockprofile: %v\n", err)
				return
			}
			if err := pprof.Lookup("block").WriteTo(f, 0); err != nil {
				fmt.Fprintf(os.Stderr, "blockprofile: %v\n", err)
			}
			_ = f.Close()
			runtime.SetBlockProfileRate(0)
		}
	}
	stopMutex := func() {}
	if path := os.Getenv("ARTIO_MUTEXPROFILE"); path != "" {
		frac := 1
		if v := os.Getenv("ARTIO_MUTEXPROFILE_FRACTION"); v != "" {
			if n, err := strconv.Atoi(v); err == nil && n > 0 {
				frac = n
			}
		}
		runtime.SetMutexProfileFraction(frac)
		stopMutex = func() {
			f, err := os.Create(path) // #nosec G304 G703 -- path is the ARTIO_MUTEXPROFILE env var, set by whoever starts the process to investigate it; receives a mutex profile only
			if err != nil {
				fmt.Fprintf(os.Stderr, "mutexprofile: %v\n", err)
				return
			}
			if err := pprof.Lookup("mutex").WriteTo(f, 0); err != nil {
				fmt.Fprintf(os.Stderr, "mutexprofile: %v\n", err)
			}
			_ = f.Close()
			runtime.SetMutexProfileFraction(0)
		}
	}

	// Traces are buffered; a process that exits without flushing loses the
	// spans for exactly the calls a slow run would want to see.
	exit := func(code int) {
		stopProfile()
		stopBlock()
		stopMutex()
		flushTraces()
		os.Exit(code)
	}
	switch os.Args[1] {
	case "-version", "--version", "version", "-h", "--help", "help":
	default:
		// Before any connection: a malformed proxy variable is refused, a
		// proxy in use is announced, and every manifest records it.
		p, err := ProxyStartup()
		if err != nil {
			fmt.Fprintln(os.Stderr, "artio-extract:", err)
			exit(2)
		}
		manifest.Proxy = p
	}
	switch os.Args[1] {
	case "unload":
		exit(runUnload(os.Args[2:]))
	case "premint":
		exit(runPremint(os.Args[2:]))
	case "sql":
		exit(runSQL(os.Args[2:]))
	case "kafka":
		exit(runKafka(os.Args[2:]))
	case "files":
		exit(runFiles(os.Args[2:]))
	case "connect":
		exit(runConnect(os.Args[2:]))
	case "verify":
		exit(runVerify(os.Args[2:]))
	case "resync":
		exit(runResync(os.Args[2:]))
	case "-version", "--version", "version":
		// An installed binary has to be able to say which build it is. Every
		// manifest this platform wrote recorded tool_version "dev", because
		// the field existed and nothing set it.
		fmt.Println(version.String("artio-extract"))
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

func runUnload(args []string) int {
	fs := flag.NewFlagSet("unload", flag.ExitOnError)
	loadcard := fs.String("loadcard", "", "LOAD control card path")
	copybookPath := fs.String("copybook", "", "COBOL copybook path (alternative schema source)")
	layoutSpec := fs.String("layout", "",
		"positional layout as JSON: [{\"name\":\"first_name\",\"start\":1,\"end\":10},…].\n		For an ASCII flat file, where the person who has the file has the\n		positions rather than a copybook")
	schemaOnly := fs.Bool("schema-only", false, "print the manifest schema as JSON and exit (no data read)")
	data := fs.String("data", "", "UNLOAD dataset path")
	dataFD := addDataFDFlag(fs)
	out := fs.String("out", "", "output Parquet path")
	codePage := fs.String("code-page", "cp037", "EBCDIC code page")
	encoding := fs.String("encoding", "ebcdic",
		"how the bytes are encoded: ebcdic or ascii. A positional file is not\n		necessarily a mainframe one, and decoding an ASCII layout as EBCDIC\n		produces a file of plausible-looking rubbish rather than an error")
	asciiCharset := fs.String("ascii-charset", "ascii",
		"for -encoding ascii: ascii, latin1 or windows-1252")
	recordFormat := fs.String("record-format", "fixed",
		"how records are framed: fixed, rdw or bdw. Independent of -encoding: an\n		EBCDIC file may be any of the three, and decoding a variable-length file\n		as fixed produces plausible rubbish rather than an error")
	skipFramingCheck := fs.Bool("skip-framing-check", false,
		"do not refuse a -record-format the file's own descriptors contradict")
	var mirrors repeatable
	fs.Var(&mirrors, "mirror",
		"also write every shard here, at the same time as -out. Repeatable. One\n\t\tread of the source, so the copies cannot disagree; any location failing\n\t\tfails the run")
	table := fs.String("table", "", "table label for the manifest")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	resolveChain := addChainFlags(fs)
	manifestPath := fs.String("manifest", "", "manifest output path")
	renameSpec := fs.String("rename", "", "column aliases as src=dst[,src=dst...] (contract schema.fields[].target)")
	dropSpec := fs.String("drop", "", "columns to leave out of the output, comma separated (contract schema.fields[].skip)")
	addSpec := fs.String("add", "", "constant columns as name:type=value[,...] (contract schema.added)")
	shardBytes := fs.Int64("shard-bytes", 0,
		"roll to a new output at about this size (0 writes one file); the memory\n		budget on the source system, and with an object-store destination the\n		point at which a completed shard leaves this machine")
	spillDir := fs.String("spill-dir", "",
		"keep a local copy of each shard while it uploads, and retain it if the\n		upload fails, so a run against an unreachable destination does not lose\n		what it read")
	decodeWorkers := fs.Int("decode-workers", 0,
		"decode this many record ranges at the same time (0 or 1 reads on a\n		single core). Needs -record-format fixed, where a record boundary is\n		arithmetic and nothing has to be scanned to find it. Not an EBCDIC\n		limit: an EBCDIC file may be fixed, rdw or bdw. Combines with\n		-shard-bytes: that sets how large a piece is, this sets how many are\n		decoded at once, and only that many outputs are ever open")
	// Parquet compression. Exposed because it is a large share of the work:
	// a CPU profile of a 2M-row unload put 57% of samples inside the Parquet
	// writer, a quarter of that in the codec. An operator moving data inside
	// one estate can trade size for speed; one shipping it over a link cannot.
	compression := fs.String("compression", "",
		"parquet codec: snappy (default), zstd, gzip, or none")
	batchRows := fs.Int("batch-rows", 0,
		"records decoded before the batch is handed on (0 uses the default of\n		8192). It is the unit every later stage works in: the tokenize stage\n		protects one batch at a time, and a vault-token column turns each batch\n		into requests, so this decides how much work one round trip carries")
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

	given := 0
	for _, v := range []string{*loadcard, *copybookPath, *layoutSpec} {
		if v != "" {
			given++
		}
	}
	if given != 1 {
		fmt.Fprintln(os.Stderr,
			"unload requires exactly one of -loadcard, -copybook or -layout")
		return 2
	}
	if *schemaOnly {
		return unloadSchemaOnly(*loadcard, *copybookPath, *layoutSpec)
	}
	if err := adoptDataFD(*dataFD, *data); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if *data == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "unload requires -data and -out")
		return 2
	}
	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}

	m := manifest.New("db2-unload", *table)
	m.Description = *description

	// Schema: parse the LOAD card once for the manifest's field list and
	// fingerprint. (convert.RunDB2Files parses it again internally; a
	// single parse is a later optimization, correctness first.)
	// Two schema sources, both producing a copybook.Node: a DB2 UNLOAD LOAD
	// control card, or the COBOL copybook itself. artio-decode has always
	// handled both; only the loadcard reached this far, so a copybook-described
	// mainframe file could not be run through a contract at all.
	// Three ways to describe the same record, all producing one node: a DB2
	// LOAD card, a COBOL copybook, or a positional layout. A layout becomes a
	// copybook rather than a second decoder, so the decoding, the types and
	// the record framing are the ones already in use.
	schemaPath := *loadcard
	if *copybookPath != "" {
		schemaPath = *copybookPath
	}
	var schemaText []byte
	if *layoutSpec == "" {
		schemaText, err = os.ReadFile(schemaPath) // #nosec G304 -- schemaPath is the -loadcard or -copybook flag of unload; read-only schema text
		if err != nil {
			fmt.Fprintf(os.Stderr, "read schema source: %v\n", err)
			return 1
		}
	}
	var root *copybook.Node
	switch {
	case *layoutSpec != "":
		fields, lerr := layout.Parse(*layoutSpec)
		if lerr != nil {
			fmt.Fprintln(os.Stderr, lerr)
			return 2
		}
		generated := layout.Copybook(fields, *table)
		schemaText = []byte(generated)
		schemaPath = "(layout)"
		root, err = copybook.Parse(generated)
	case *copybookPath != "":
		root, err = copybook.Parse(string(schemaText))
	default:
		root, err = db2.Parse(string(schemaText))
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "parse schema source: %v\n", err)
		return 1
	}
	// The types the writer will actually produce, taken from the writer's own
	// schema builder. Deriving them from the descriptor string instead would be
	// a second copy of a rule that already exists here.
	decodeCfg, err := cfgFor(*codePage, *encoding, *asciiCharset, *recordFormat)
	if c := strings.ToLower(strings.TrimSpace(*compression)); c != "" {
		switch c {
		case "snappy", "zstd", "gzip", "none", "uncompressed":
			decodeCfg.Compression = c
		default:
			fmt.Fprintf(os.Stderr, "-compression %q: want snappy, zstd, gzip or none\n", *compression)
			return 2
		}
	}
	if *batchRows > 0 {
		decodeCfg.BatchSize = *batchRows
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	// A wrong framing is not self-announcing: a blocked file read as rdw
	// returns one row per block and exit 0, dropping the rest.
	if !*skipFramingCheck {
		if err := checkFraming(*data, decodeCfg, false); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}
	// ODO means the record's length varies, so fixed framing contradicts the
	// copybook. Left to run it misaligns and panics inside the Arrow builder
	// with a row-count mismatch, which names neither the file nor the cause.
	if decodeCfg.RecordFormat == config.FormatFixed &&
		copybook.HasODO(root) && decodeCfg.VariableSizeOccurs {
		fmt.Fprintln(os.Stderr,
			"the copybook has OCCURS DEPENDING ON, so records vary in length, "+
				"but -record-format is fixed. Pass -record-format rdw or bdw, "+
				"or -O variable_size_occurs=false if the records really are "+
				"padded to their maximum width")
		return 2
	}
	// The fields and the fingerprint are taken from the SOURCE names, so drift
	// detection keeps comparing like with like and adding an alias to a running
	// pipeline does not read as a schema change; renames come later. FILLER
	// fields are resolved first, exactly as the converter resolves them for the
	// file it writes (dropped, or kept as FILLER_1, FILLER_2, ...): a manifest
	// that listed two columns named "filler" against a file that held filler_1
	// and filler_2 was refused by every loader for every copybook with a
	// FILLER in it, which is most of them.
	copybook.ResolveFillers(root, decodeCfg.DropGroupFillers, decodeCfg.DropValueFillers)
	m.Schema.Fields = writtenFields(root, decodeCfg)
	m.Schema.Fingerprint = manifest.Fingerprint(m.Schema.Fields)

	renames, err := parseRenames(*renameSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "rename: %v\n", err)
		return 2
	}
	dropped := parseList(*dropSpec)
	if len(dropped) > 0 {
		known := map[string]bool{}
		for _, f := range m.Schema.Fields {
			known[f.Name] = true
		}
		var unknown []string
		for _, name := range dropped {
			if !known[name] {
				unknown = append(unknown, name)
			}
		}
		if len(unknown) > 0 {
			sort.Strings(unknown)
			fmt.Fprintf(os.Stderr, "drop: no such source column: %s\n", strings.Join(unknown, ", "))
			return 2
		}
		drop := map[string]bool{}
		for _, name := range dropped {
			drop[name] = true
		}
		for i := range m.Schema.Fields {
			if drop[m.Schema.Fields[i].Name] {
				m.Schema.Fields[i].Skip = true
			}
		}
	}

	if len(renames) > 0 {
		for i := range m.Schema.Fields {
			if target, ok := renames[m.Schema.Fields[i].Name]; ok {
				m.Schema.Fields[i].Target = target
			}
		}
		// Checked against the manifest's own field list rather than by mutating
		// the tree: convert re-reads the copybook from disk, so a tree mutated
		// here would rename the manifest and leave the Parquet file untouched —
		// precisely the disagreement this platform has already shipped once.
		if missing := unmatchedRenames(m.Schema.Fields, renames); len(missing) > 0 {
			fmt.Fprintf(os.Stderr, "rename: no such source column: %s\n", strings.Join(missing, ", "))
			return 2
		}
	}

	// Source identity (hash inputs BEFORE conversion so the manifest
	// records exactly what was consumed).
	if *layoutSpec != "" {
		// There is no schema file to hash. What was consumed is the layout, so
		// that is what the manifest records — a run described by positions
		// should be reproducible from the positions.
		sum := sha256.Sum256([]byte(*layoutSpec))
		m.Source.LoadcardSHA256 = "sha256:" + hex.EncodeToString(sum[:])
	} else if m.Source.LoadcardSHA256, _, err = manifest.FileSHA256(schemaPath); err != nil {
		fmt.Fprintf(os.Stderr, "hash schema source: %v\n", err)
		return 1
	}
	m.Source.LoadcardPath = schemaPath
	// The data file's hash runs beside the conversion, which reads the same
	// bytes; it is collected before the manifest is written.
	dataHash := manifest.FileSHA256Async(*data)
	m.Source.DataPath = *data

	// Decode via mainframeconv (the engine artio-decode was a fork of).
	added, err := parseAdded(*addSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "add: %v\n", err)
		return 2
	}
	for _, a := range added {
		// Recorded in the manifest so the file's full column list is described
		// in one place. Marked so nothing mistakes it for a source column.
		m.Schema.Fields = append(m.Schema.Fields, manifest.Field{
			Name: a.Name, Type: a.Type, IcebergType: a.Type, Generated: true,
		})
	}

	// The stages run inside the Parquet writer's flush, on each decoded batch, so a
	// protected column is never written in the clear — not even to the file
	// that stays on this machine.
	// Sized against the decode fan-out: this path runs -decode-workers
	// transform chains at once and they share one budget. See vaultBudget.
	stage, err := buildStage(*tokSpec, *table, *tokWorkers,
		vaultBudget(*vaultConc, *decodeWorkers),
		keyringBudget(*keyringConc, *decodeWorkers), *vaultWindow)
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

	cfg := decodeCfg
	cfg.Transform = asTransform(stages)
	cfg.Rename = renames
	cfg.Drop = dropped
	cfg.AddColumns = added
	rows, shards, pending, err := decodeTo(append([]string{*out}, mirrors...), *data, schemaText,
		*copybookPath != "" || *layoutSpec != "", *shardBytes, *spillDir, *decodeWorkers, cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "convert: %v\n", err)
		return 1
	}
	for _, p := range pending {
		m.Output.PendingSync = append(m.Output.PendingSync, manifest.Pending{
			Local: p.Local, Name: p.Name, Bytes: p.Bytes, Reason: p.Reason,
		})
	}

	// One shard collapses to the single-output manifest this command has always
	// written; several add a parts list. Same function the other extractors use,
	// so a mainframe run and a database run describe their output identically.
	size, digest := recordShards(m, shards, *out, "")
	m.Output.Bytes, m.Output.SHA256, m.Output.Rows = size, digest, rows
	m.Output.Mirrors = mirrors
	if m.Source.DataSHA256, _, err = dataHash(); err != nil {
		fmt.Fprintf(os.Stderr, "hash data: %v\n", err)
		return 1
	}

	dqFailed := recordDQ(m, validate)
	recordTokenization(m, stage)
	if err := m.Finalize(*manifestPath, link); err != nil {
		fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
		return 1
	}
	where := *out
	if len(shards) > 1 {
		where = fmt.Sprintf("%s (%d shards)", *out, len(shards))
	}
	if len(pending) > 0 {
		// An arrow to the destination would be a lie about where the bytes are.
		fmt.Printf("artio-extract: %d rows read; %d shard(s) delivered to %s (%d bytes)\nmanifest: %s\n",
			rows, len(shards), *out, size, *manifestPath)
	} else {
		fmt.Printf("artio-extract: %d rows -> %s (%d bytes)\nmanifest: %s\n", rows, where, size, *manifestPath)
	}
	if dqFailed {
		fmt.Fprintln(os.Stderr, "artio-extract: data quality rules failed; nothing was handed on")
		return 1
	}
	// Held data is not loaded data. The rows were read and are safe, which is
	// the whole point of spilling, but the destination does not have them — so
	// this exits non-zero and says where they are, rather than letting a green
	// run stand for an extract that never arrived.
	if len(pending) > 0 {
		var held int64
		for _, p := range pending {
			held += p.Bytes
		}
		fmt.Fprintf(os.Stderr,
			"artio-extract: %d of %d shard(s) did not reach %s and are held locally (%d bytes)\n",
			len(pending), len(shards)+len(pending), *out, held)
		for _, p := range pending {
			fmt.Fprintf(os.Stderr, "  %s\n    was for: %s\n    because: %s\n",
				p.Local, p.Name, p.Reason)
		}
		fmt.Fprintf(os.Stderr,
			"artio-extract: the source was read successfully; push these with\n"+
				"  artio-extract resync -manifest %s\n", *manifestPath)
		return 1
	}
	return 0
}

// decodeTo runs the mainframe decode into out, which may be a local path or an
// object URL.
//
// The convert package's *Files helpers create the output themselves, so they
// can only write locally; the underlying RunDB2 and RunWithConfig take an
// io.Writer, which is what lets an UNLOAD dataset land at the destination with
// no copy on the source machine. For a mainframe extract that matters twice
// over: the dataset is usually the largest thing the platform reads, and it is
// the most sensitive.
//
// It shards when asked to. convert owns the decode loop and its Parquet writer,
// so the rolling lives there and this supplies the opener — which is what lets
// a shard boundary be an upload completing rather than a file being renamed.
// A target of zero writes a single object, byte for byte what it always did.
func decodeTo(outs []string, dataPath string, schemaText []byte, isCopybook bool,
	shardBytes int64, spillDir string, workers int, cfg config.Config) (
	rows int, shards []pipeline.Shard, pending []pipeline.Spilled, err error) {
	in, err := datafile.Open(dataPath) // #nosec G304 -- dataPath is the -data flag of unload or premint (decodeTo's two callers); opened read-only
	if err != nil {
		return 0, nil, nil, err
	}
	defer in.Close()

	sink, base, err := pipeline.NewMirrorSink(outs)
	if err != nil {
		return 0, nil, nil, err
	}
	out := outs[0]
	// Insurance on the read, when asked for. A shard whose upload fails stays
	// on this machine instead of being discarded.
	var spill *pipeline.SpillSink
	if spillDir != "" {
		spill, err = pipeline.NewSpillSink(sink, spillDir, base)
		if err != nil {
			return 0, nil, nil, err
		}
		sink = spill
	}

	// Each shard is measured and digested on the way past, so nothing is read
	// back — for a remote shard that would mean downloading what was just
	// uploaded. The counter has to be per shard: one digest spanning several
	// objects describes none of them.
	// Keyed by the shard's own index rather than by the order the opener happened
	// to be called in. A serial run calls it 0, 1, 2 and the two are the same
	// thing; a parallel run has several ranges in flight and finishes them in
	// whatever order they finish, so position stops meaning anything and a
	// digest recorded against the wrong shard is a manifest that lies.
	var (
		mu      sync.Mutex
		names   = map[int]string{}
		counted = map[int]*countingWriter{}
	)
	open := func(n int) (io.WriteCloser, error) {
		w, name, err := sink.Create(n)
		if err != nil {
			return nil, err
		}
		c := &countingWriter{w: w, h: sha256.New(), c: w}
		mu.Lock()
		names[n] = name
		counted[n] = c
		mu.Unlock()
		return c, nil
	}

	var (
		stats  []convert.ShardStat
		runErr error
	)
	if workers > 1 {
		stats, runErr = runDecodeParallel(string(schemaText), dataPath, open, isCopybook, workers, shardBytes, cfg)
	} else {
		stats, runErr = runDecode(string(schemaText), in, open, isCopybook, shardBytes, cfg)
	}
	for _, s := range stats {
		rows += s.Rows
	}
	if spill != nil {
		pending = spill.Pending()
		// The sink reports a shard's destination as scheme://host/key, which is
		// where it was going but not how to get there: an S3-compatible store
		// carries its endpoint, region and addressing style in the query string
		// of the output URL. Dropped, a resync of a MinIO extract would go to
		// real AWS and fail on credentials — or worse, not fail.
		if q := queryOf(out); q != "" {
			for i := range pending {
				if !strings.Contains(pending[i].Name, "?") {
					pending[i].Name += "?" + q
				}
			}
		}
	}
	if runErr != nil {
		return rows, nil, pending, runErr
	}
	// A held shard is not a written shard. It was counted and digested like any
	// other, but the bytes are on this machine rather than at the destination,
	// and putting it in the parts list would be the manifest asserting the
	// opposite.
	held := make(map[int]bool, len(pending))
	for _, p := range pending {
		held[p.N] = true
	}
	// Trusting the counter over convert's own byte total: this one saw every
	// byte that reached the sink, footer included.
	//
	// stats is in shard order and so is this list, whichever order the shards
	// were actually written in — the parts list describes the file from its
	// first row to its last, which is the only order a reader can use.
	for i, s := range stats {
		c, ok := counted[i]
		if !ok || held[i] {
			continue
		}
		shards = append(shards, pipeline.Shard{
			Name:   names[i],
			Bytes:  c.n,
			SHA256: "sha256:" + hex.EncodeToString(c.h.Sum(nil)),
			Rows:   int64(s.Rows),
		})
	}
	return rows, shards, pending, nil
}

// queryOf returns the store-configuration query from an output URL, if it has
// one. A local path never does.
func queryOf(out string) string {
	u, err := url.Parse(out)
	if err != nil {
		return ""
	}
	return u.RawQuery
}

// countingWriter measures and digests on the way past, and closes what it wraps.
//
// Close is not deferred anywhere: for an object store it is the upload
// completing, so its error is the write's error and has to reach the caller.
type countingWriter struct {
	w io.Writer
	c io.Closer
	h hash.Hash
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	if n > 0 {
		c.h.Write(p[:n])
	}
	return n, err
}

func (c *countingWriter) Close() error {
	if c.c == nil {
		return nil
	}
	return c.c.Close()
}

func runDecode(schemaText string, in io.Reader, open convert.ShardOpener,
	isCopybook bool, shardBytes int64, cfg config.Config) ([]convert.ShardStat, error) {
	if isCopybook {
		return convert.RunShardedWithConfig(schemaText, in, open, shardBytes, cfg)
	}
	return convert.RunDB2Sharded(schemaText, in, open, shardBytes, cfg)
}

// unloadSchemaOnly prints the schema exactly as the manifest will report it.
//
// This exists because the authoring tool and the engine were describing the
// same copybook differently: artio-decode's JSON emit normalises COBOL names to
// snake_case and types to "string", while the run manifest keeps CUSTOMER-ID and
// display:cat0:x10. A contract authored from the first and executed against the
// second fails drift detection on its very first run, reporting every column as
// both new and missing.
//
// The manifest is the authority, because it is what the engine compares against.
// So the authoring tool asks for the schema in exactly that shape rather than
// deriving its own — one representation, not two that must be kept in step.
//
// No data is read: the schema comes from the copybook or the load card alone.
func unloadSchemaOnly(loadcard, copybookPath, layoutSpec string) int {
	// A layout describes the record without a file to read it from, and the
	// schema it yields has to be the one the run will produce — this is what
	// the authoring tool asks for, and a different answer here fails drift
	// detection on the first run.
	if layoutSpec != "" {
		fields, lerr := layout.Parse(layoutSpec)
		if lerr != nil {
			fmt.Fprintln(os.Stderr, lerr)
			return 2
		}
		root, perr := copybook.Parse(layout.Copybook(fields, "LAYOUT-RECORD"))
		if perr != nil {
			fmt.Fprintf(os.Stderr, "parse layout: %v\n", perr)
			return 1
		}
		return emitSchema(root)
	}

	schemaPath := loadcard
	if copybookPath != "" {
		schemaPath = copybookPath
	}
	text, err := os.ReadFile(schemaPath) // #nosec G304 -- schemaPath is the -loadcard or -copybook flag, passed from runUnload for -schema-only; read-only
	if err != nil {
		fmt.Fprintf(os.Stderr, "read schema source: %v\n", err)
		return 1
	}
	var root *copybook.Node
	if copybookPath != "" {
		root, err = copybook.Parse(string(text))
	} else {
		root, err = db2.Parse(string(text))
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "parse schema source: %v\n", err)
		return 1
	}
	return emitSchema(root)
}

// emitSchema prints the field list and fingerprint for a parsed record.
//
// Shared by every way of describing one — a LOAD card, a copybook, a layout —
// so that the same record cannot be reported differently depending on how it
// was described. The authoring tool compares what it stores against what a run
// produces, and a difference here is drift on the first run.
func emitSchema(root *copybook.Node) int {
	// The authoring UI needs the destination type, and the source descriptor
	// cannot answer that: display:cat0:x10 is what the copybook declared, not
	// what the table will hold. writtenFields records both.
	schemaCfg, _ := cfgFor("", "", "", "")
	fields := writtenFields(root, schemaCfg)
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(map[string]any{
		"fields":      fields,
		"fingerprint": manifest.Fingerprint(fields),
	}); err != nil {
		fmt.Fprintf(os.Stderr, "encode schema: %v\n", err)
		return 1
	}
	return 0
}

// parseRenames reads the -rename spec: src=dst pairs, comma separated.
//
// The source name is the sanitised one the manifest reports — the same name the
// contract's schema.fields carry — so what the author saw when they wrote the
// alias is what is matched here.
func parseRenames(spec string) (map[string]string, error) {
	out := map[string]string{}
	if strings.TrimSpace(spec) == "" {
		return out, nil
	}
	for _, pair := range strings.Split(spec, ",") {
		src, dst, ok := strings.Cut(strings.TrimSpace(pair), "=")
		if !ok || src == "" || dst == "" {
			return nil, fmt.Errorf("%q is not src=dst", pair)
		}
		if prior, dup := out[src]; dup && prior != dst {
			return nil, fmt.Errorf("%s renamed twice (%s and %s)", src, prior, dst)
		}
		out[src] = dst
	}
	return out, nil
}

// unmatchedRenames reports aliases naming a column the source does not have.
//
// An alias that matches nothing is an error, not a no-op. Ignored, it produces
// a table whose column names disagree with the contract that describes it, and
// the person who finds out is running a query weeks later.
func unmatchedRenames(fields []manifest.Field, renames map[string]string) []string {
	have := make(map[string]bool, len(fields))
	for _, f := range fields {
		have[f.Name] = true
	}
	var missing []string
	for src := range renames {
		if !have[src] {
			missing = append(missing, src)
		}
	}
	sort.Strings(missing)
	return missing
}

// cfgFor builds the decode config, in one place so the schema consulted for
// types is built with the same options as the one used to write.
// repeatable collects a flag given more than once.
type repeatable []string

func (r *repeatable) String() string { return strings.Join(*r, ",") }
func (r *repeatable) Set(v string) error {
	v = strings.TrimSpace(v)
	if v == "" {
		return fmt.Errorf("empty destination")
	}
	*r = append(*r, v)
	return nil
}

func cfgFor(codePage, encoding, charset, recordFormat string) (config.Config, error) {
	// Default() rather than a bare literal: the RDW/BDW descriptors are
	// big-endian and count themselves, and a zero-valued struct says the
	// opposite of both. Harmless while fixed was the only reachable framing.
	cfg := config.Default()
	artioDecodeDefaults(&cfg)
	if codePage != "" {
		cfg.EBCDICCodePage = codePage
	}
	if charset != "" {
		cfg.AsciiCharset = charset
	}
	// Framing is orthogonal to encoding: an EBCDIC file may be fixed, RDW or
	// BDW. Left unset it is the zero value, which is FormatFixed — so a
	// variable-length file was decoded as fixed and produced plausible rubbish.
	switch strings.ToLower(strings.TrimSpace(recordFormat)) {
	case "", "fixed", "f", "fb":
		cfg.RecordFormat = config.FormatFixed
	case "rdw", "v":
		cfg.RecordFormat = config.FormatRDW
	case "bdw", "vb":
		cfg.RecordFormat = config.FormatBDW
	default:
		return cfg, fmt.Errorf(
			"record-format %q is not fixed, rdw or bdw", recordFormat)
	}
	// No field ids in the file. They would be numbered by position, which
	// agrees with the table for the file the table was created from and with
	// nothing after the source gains a column in the middle: a reader trusts
	// a file's ids over the table's name mapping, and on day 4 of the demo
	// the card feed's new AUTH-CHANNEL was read as ref_code_01 and every
	// column after it as its neighbour. The table's name mapping resolves a
	// file without ids, and artio-load keeps that mapping current; an engine
	// that cannot follow a name mapping is a smaller problem than a column
	// read as the wrong data. Ids that are right would have to come from the
	// table, which this command does not know.
	cfg.IcebergFieldIDs = false
	switch strings.ToLower(strings.TrimSpace(encoding)) {
	case "", "ebcdic":
		cfg.Encoding = config.EncodingEBCDIC
	case "ascii":
		// The code page is an EBCDIC notion and means nothing here; the
		// charset is what selects the ASCII variant.
		cfg.Encoding = config.EncodingASCII
	default:
		return cfg, fmt.Errorf("encoding %q is not ebcdic or ascii", encoding)
	}
	return cfg, nil
}

// artioDecodeDefaults sets what artio-decode always did on top of
// mainframeconv's defaults, now that its packages are mainframeconv's: the
// column-at-a-time path (ARTIO_DECODE_FAST=off turns it off, and
// ARTIO_DECODE_BLOCK_ROWS sizes it), ARTIO_PARQUET_DICTIONARY, skip allowed
// for Parquet, and a failed run's partial output kept.
func artioDecodeDefaults(cfg *config.Config) {
	cfg.FastPath = os.Getenv("ARTIO_DECODE_FAST") != "off"
	if v, err := strconv.Atoi(os.Getenv("ARTIO_DECODE_BLOCK_ROWS")); err == nil && v > 0 {
		cfg.FastPathBlockRows = v
	}
	switch d := strings.ToLower(strings.TrimSpace(os.Getenv("ARTIO_PARQUET_DICTIONARY"))); d {
	case "off", "text":
		cfg.ParquetDictionary = d
	}
	cfg.ParquetSkip = true
	cfg.KeepFailedOutput = true
	// A group's leaves are columns of their own, cust_addr_city, not one
	// struct column. Every engine of Cloudera CDP 7.1.9 reads a struct, but
	// Impala 4.0 leaves one out of SELECT * and cannot return it as a value,
	// Ranger masks and filters top-level columns, and the pipeline's own
	// stages — tokenization, DQ rules, upsert keys, partition columns,
	// -rename and -drop — all name a top-level column.
	cfg.FlattenGroups = true
}

// writtenFields is the manifest's field list for a mainframe file: the columns
// the writer will produce, under its names, with their source descriptors and
// the types they are written as — all from the writer's own column list
// (parquetw.Columns) rather than from a second copy of its rules.
//
// A column the writer does not emit is not listed; the honest report for "what
// will this be in the table" is that it will not be there.
func writtenFields(root *copybook.Node, cfg config.Config) []manifest.Field {
	return manifest.FieldsFromColumns(parquetw.Columns(root, parquetw.Behaviour{
		StrictDecimal: cfg.StrictIntegralPrecision,
		DisplayString: cfg.DisplayPicAlwaysString,
		FlattenGroups: cfg.FlattenGroups,
	}))
}

// parseList reads a comma-separated flag value, ignoring blanks.
func parseList(spec string) []string {
	var out []string
	for _, item := range strings.Split(spec, ",") {
		if item = strings.TrimSpace(item); item != "" {
			out = append(out, item)
		}
	}
	return out
}

// parseAdded reads the -add spec: name:type=value entries, comma separated.
//
// The value is already resolved when it gets here — artio-run substitutes any
// ${...} reference before building the argv, so the run manifest records what
// actually went into the file rather than the rule that produced it.
func parseAdded(spec string) ([]config.AddedColumn, error) {
	var out []config.AddedColumn
	for _, entry := range parseList(spec) {
		decl, value, ok := strings.Cut(entry, "=")
		if !ok {
			return nil, fmt.Errorf("%q is not name:type=value", entry)
		}
		name, typ, ok := strings.Cut(decl, ":")
		if !ok || name == "" || typ == "" {
			return nil, fmt.Errorf("%q is not name:type=value", entry)
		}
		out = append(out, config.AddedColumn{Name: name, Type: typ, Value: value})
	}
	return out, nil
}

// parseFlags parses a subcommand that takes flags and nothing else. Go's flag
// package stops at the first argument that is not a flag and drops the flags
// after it, so such an argument is refused by name: `-bulk false` would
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
