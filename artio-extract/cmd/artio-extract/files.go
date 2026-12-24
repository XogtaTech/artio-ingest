package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/fileextract"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-tokstage"
)

// runFiles converts a file already at rest into Parquet, with a manifest.
//
// The gap this closes was found by running 234 pipelines: csv, jsonl and avro
// sources could be discovered, classified, authored and validated, and then had
// nowhere to go. ingest-only commits source files unchanged, so a source has to
// already be Parquet, and there was no converter anywhere.
//
// The manifest matters as much as the Parquet. ingest-only refuses to start
// without one and nothing wrote one for a pre-existing file, so a landing
// process had to synthesise it by hand and keep its schema fingerprint in step
// with the contract's. Producing both here means they agree by construction.
func runFiles(args []string) int {
	fs := flag.NewFlagSet("files", flag.ExitOnError)
	src := fs.String("data", "", "source file (csv, jsonl, avro)")
	dataFD := addDataFDFlag(fs)
	out := fs.String("out", "", "output Parquet path")
	format := fs.String("format", "", "override detection: csv | jsonl | avro | parquet")
	label := fs.String("table", "", "table label for the manifest")
	noHeader := fs.Bool("no-header", false,
		"the first line of a CSV is data, not column names; columns become c1, c2, …")
	delimiter := fs.String("delimiter", "",
		"CSV field separator (default comma); a single character")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	resolveChain := addChainFlags(fs)
	manifestPath := fs.String("manifest", "", "manifest output path (default: <out>.manifest.json)")
	schemaOnly := fs.Bool("schema-only", false, "print the schema as JSON and exit")
	renameSpec := fs.String("rename", "", "column aliases as src=dst[,src=dst...]")
	dropSpec := fs.String("drop", "", "columns to leave out, comma separated")
	shardBytes := fs.Int64("shard-bytes", 0,
		"roll to a new output file at about this many bytes (default 128MB)")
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

	if *src == "" {
		fmt.Fprintln(os.Stderr, "files requires -data")
		return 2
	}
	if err := adoptDataFD(*dataFD, *src); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if !*schemaOnly && *out == "" {
		fmt.Fprintln(os.Stderr, "files requires -out")
		return 2
	}

	kind, err := fileextract.Detect(*src, *format)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	// A Parquet source is copied to -out rather than rewritten. Refusing it
	// here assumed the file was already somewhere the table could read it,
	// which is only true when the platform runs beside the warehouse. Pushing
	// from where the data is means it still has to move.

	// The schema is read by converting to a scratch file, because the only
	// honest answer to "what columns will this produce" is the one the
	// converter produces. A separate header-sniffing path would be a second
	// implementation, and the contract's fingerprint is compared against this
	// manifest's on every run.
	if *schemaOnly {
		tmp, err := os.CreateTemp("", "artio-schema-*.parquet")
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		tmp.Close()
		defer os.Remove(tmp.Name())

		res, err := fileextract.Convert(*src, tmp.Name(), kind, nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, "convert:", err)
			return 1
		}
		fields := fieldsFor(res.Columns)
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(map[string]any{
			"fields":      fields,
			"fingerprint": manifest.Fingerprint(fields),
			"rows":        res.Rows,
			"format":      string(kind),
		}); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		return 0
	}

	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}
	if *label == "" {
		// The label is the dataset the protection is scoped to. Taken from
		// -data, it was the path as typed, so the same key and the same file
		// gave different tokens for ./a.csv, a.csv, /abs/a.csv and C:\x\a.csv,
		// and a join across two runs failed for no reason anyone could see.
		// Where the label decides the output, it has to be named.
		if cols := datasetBoundColumns(*tokSpec); len(cols) > 0 {
			fmt.Fprintf(os.Stderr, "files: -table is required when -tokenize protects %s: "+
				"the dataset name is part of those tokens (and, for encrypt, of what Artio "+
				"Keyring records), and -data is a path, which is spelled differently from "+
				"one run, directory or machine to the next. Pass -table with the dataset's "+
				"name. To keep producing the tokens an earlier run made without -table, "+
				"pass -table with -data exactly as that run spelled it\n",
				strings.Join(cols, ", "))
			return 2
		}
		*label = *src
	}

	m := manifest.New("files", *label)
	m.Description = *description
	if m.Source.DataSHA256, _, err = manifest.FileSHA256(*src); err != nil {
		fmt.Fprintf(os.Stderr, "hash source: %v\n", err)
		return 1
	}
	m.Source.DataPath = *src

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

	csvOpts := fileextract.CSVOptions{NoHeader: *noHeader}
	if d := *delimiter; d != "" {
		// One character, because a separator is one character. Anything longer
		// is a typo or an escape somebody expected us to interpret, and
		// guessing which would read the whole file wrong without failing.
		runes := []rune(d)
		if len(runes) != 1 {
			fmt.Fprintf(os.Stderr,
				"-delimiter must be a single character, got %q\n", d)
			return 2
		}
		csvOpts.Delimiter = runes[0]
	}

	res, err := fileextract.ConvertSharded(*src, *out, kind, *shardBytes, stages, csvOpts)
	if err != nil {
		fmt.Fprintln(os.Stderr, "convert:", err)
		return 1
	}

	fields := fieldsFor(res.Columns)
	renames, err := parseRenames(*renameSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "rename: %v\n", err)
		return 2
	}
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
	if digest == "" {
		// A straight Parquet copy writes the file itself rather than going
		// through the sharded writer, so it is measured here.
		digest, size, err = manifest.FileSHA256(*out)
		if err != nil {
			fmt.Fprintf(os.Stderr, "hash output: %v\n", err)
			return 1
		}
		m.Output.Path = *out
	}
	m.Output.Bytes, m.Output.SHA256, m.Output.Rows = size, digest, int(res.Rows)

	dqFailed := recordDQ(m, validate)
	recordTokenization(m, stage)
	if err := m.Finalize(*manifestPath, link); err != nil {
		fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
		return 1
	}
	fmt.Printf("artio-extract: %s %d rows -> %s (%d bytes)\nmanifest: %s\n",
		kind, res.Rows, *out, size, *manifestPath)
	if dqFailed {
		fmt.Fprintln(os.Stderr, "artio-extract: data quality rules failed; nothing was handed on")
		return 1
	}
	return 0
}

// fieldsFor describes the columns the converter writes.
//
// Every one is a string, and the manifest says so rather than guessing
// something more specific. A text file carries no declared types; inferring
// them from the values would put a guess in the contract that drift detection
// then enforces on every later run, and the first row with a leading zero would
// look like the source had changed.
func fieldsFor(cols []string) []manifest.Field {
	out := make([]manifest.Field, 0, len(cols))
	for _, c := range cols {
		out = append(out, manifest.Field{
			Name:         c,
			Type:         "string",
			Nullable:     true,
			PhysicalType: "utf8",
			IcebergType:  "string",
		})
	}
	return out
}

// datasetBoundColumns names the columns of a -tokenize spec whose result
// depends on the dataset name: fpe and pseudonymize below shared scope, whose
// tweak is derived from it, and encrypt, whose dataset Artio Keyring records
// against every subject for erasure. Mask, vault-token and shared-scope
// columns do not use it. A spec that does not parse names none here;
// buildStage reports it.
func datasetBoundColumns(spec string) []string {
	if strings.TrimSpace(spec) == "" {
		return nil
	}
	var cols []tokstage.Column
	if err := json.Unmarshal([]byte(spec), &cols); err != nil {
		return nil
	}
	var out []string
	for _, c := range cols {
		switch c.Mode {
		case tokstage.ModeFPE, tokstage.ModePseudonymize:
			if strings.EqualFold(strings.TrimSpace(c.TweakScope), "shared") {
				continue
			}
		case tokstage.ModeEncrypt:
		default:
			continue
		}
		out = append(out, fmt.Sprintf("%s (%s)", c.Name, c.Mode))
	}
	return out
}
