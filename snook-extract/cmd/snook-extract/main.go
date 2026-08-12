// snook-extract: raw database extraction to Parquet with chain-of-custody
// manifests. See README.md.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"

	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"
	"github.com/XogtaTech/snook-decode/config"
	"github.com/XogtaTech/snook-decode/convert"

	"github.com/XogtaTech/snook-extract/internal/manifest"
)

func usage() {
	fmt.Fprintf(os.Stderr, `snook-extract — raw extraction to Parquet with manifests

Usage:
  snook-extract unload (-loadcard <file.ctl> | -copybook <file.cpy>) -data <file.dat> -out <file.parquet> [options]
  snook-extract sql    -driver <postgres|mysql|sqlserver|oracle|db2> -dsn <dsn> -out <path> (-query <sql> | -from-table <t>)
  snook-extract snapshot -driver <postgres|sqlserver> -dsn <dsn> (-query <sql> | -from-table <t>) ...
  snook-extract verify -manifest <file.manifest.json> [-prev-manifest <file>]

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
	switch os.Args[1] {
	case "unload":
		os.Exit(runUnload(os.Args[2:]))
	case "sql":
		os.Exit(runSQL(os.Args[2:]))
	case "snapshot":
		os.Exit(runSnapshot(os.Args[2:]))
	case "verify":
		os.Exit(runVerify(os.Args[2:]))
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
	schemaOnly := fs.Bool("schema-only", false, "print the manifest schema as JSON and exit (no data read)")
	data := fs.String("data", "", "UNLOAD dataset path")
	out := fs.String("out", "", "output Parquet path")
	codePage := fs.String("code-page", "cp037", "EBCDIC code page")
	table := fs.String("table", "", "table label for the manifest")
	prev := fs.String("prev-manifest", "", "previous manifest (hash chain)")
	manifestPath := fs.String("manifest", "", "manifest output path")
	_ = fs.Parse(args)

	if (*loadcard == "") == (*copybookPath == "") {
		fmt.Fprintln(os.Stderr, "unload requires exactly one of -loadcard or -copybook")
		return 2
	}
	if *schemaOnly {
		return unloadSchemaOnly(*loadcard, *copybookPath)
	}
	if *data == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "unload requires -data and -out")
		return 2
	}
	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}

	m := manifest.New("db2-unload", *table)

	// Schema: parse the LOAD card once for the manifest's field list and
	// fingerprint. (convert.RunDB2Files parses it again internally; a
	// single parse is a later optimization, correctness first.)
	// Two schema sources, both producing a copybook.Node: a DB2 UNLOAD LOAD
	// control card, or the COBOL copybook itself. snook-decode has always
	// handled both; only the loadcard reached this far, so a copybook-described
	// mainframe file could not be run through a contract at all.
	schemaPath := *loadcard
	if *copybookPath != "" {
		schemaPath = *copybookPath
	}
	schemaText, err := os.ReadFile(schemaPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "read schema source: %v\n", err)
		return 1
	}
	var root *copybook.Node
	if *copybookPath != "" {
		root, err = copybook.Parse(string(schemaText))
	} else {
		root, err = db2.Parse(string(schemaText))
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "parse schema source: %v\n", err)
		return 1
	}
	m.Schema.Fields = manifest.FieldsFromNode(root)
	m.Schema.Fingerprint = manifest.Fingerprint(m.Schema.Fields)

	// Source identity (hash inputs BEFORE conversion so the manifest
	// records exactly what was consumed).
	if m.Source.LoadcardSHA256, _, err = manifest.FileSHA256(schemaPath); err != nil {
		fmt.Fprintf(os.Stderr, "hash schema source: %v\n", err)
		return 1
	}
	m.Source.LoadcardPath = schemaPath
	if m.Source.DataSHA256, _, err = manifest.FileSHA256(*data); err != nil {
		fmt.Fprintf(os.Stderr, "hash data: %v\n", err)
		return 1
	}
	m.Source.DataPath = *data

	// Decode via the snook-decode engine.
	cfg := config.Config{EBCDICCodePage: *codePage}
	var rows int
	if *copybookPath != "" {
		rows, err = convert.RunFilesWithConfig(*copybookPath, *data, *out, cfg)
	} else {
		rows, err = convert.RunDB2Files(*loadcard, *data, *out, cfg)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "convert: %v\n", err)
		return 1
	}

	// Output identity.
	digest, size, err := manifest.FileSHA256(*out)
	if err != nil {
		fmt.Fprintf(os.Stderr, "hash output: %v\n", err)
		return 1
	}
	m.Output.Path, m.Output.Bytes, m.Output.SHA256, m.Output.Rows = *out, size, digest, rows

	if err := m.Finalize(*manifestPath, *prev); err != nil {
		fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
		return 1
	}
	fmt.Printf("snook-extract: %d rows -> %s (%d bytes)\nmanifest: %s\n", rows, *out, size, *manifestPath)
	return 0
}

// unloadSchemaOnly prints the schema exactly as the manifest will report it.
//
// This exists because the authoring tool and the engine were describing the
// same copybook differently: snook-decode's JSON emit normalises COBOL names to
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
func unloadSchemaOnly(loadcard, copybookPath string) int {
	schemaPath := loadcard
	if copybookPath != "" {
		schemaPath = copybookPath
	}
	text, err := os.ReadFile(schemaPath)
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
	fields := manifest.FieldsFromNode(root)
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
