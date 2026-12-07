// Command artio-decode converts an EBCDIC mainframe data file described by a COBOL
// copybook into a Parquet file.
//
//	artio-decode -copybook cust.cpy -data cust.dat -out cust.parquet
//	artio-decode -copybook cust.cpy -reclen-only
//	artio-decode -copybook c.cpy -data c.dat -out c.parquet \
//	         -O record_format=V -O is_rdw_big_endian=true -O rdw_adjustment=-4
//
// Options can be given as friendly flags (-codepage, -format, …) or as
// -O key=value option pairs (repeatable). -O values win on conflict. Recognized
// options that are not yet implemented cause a clear error unless
// -allow-unimplemented is set (they are then skipped with a warning).
//
// The conversion itself is mainframeconv's (github.com/xogtatech/mainframeconv,
// Apache-2.0). This command keeps artio-decode's own defaults on top of it:
// the column-at-a-time path (ARTIO_DECODE_FAST=off turns it off),
// on_record_error=skip allowed for Parquet, a failed run's valid partial file
// kept, and the fast Snappy encoder. Each is an option -O can override.
package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	"github.com/xogtatech/gomainframe/canon"
	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/mainframeconv/config"
	"github.com/xogtatech/mainframeconv/convert"
	_ "github.com/xogtatech/mainframeconv/parquetw/fastsnappy"

	// SNOOK_* variables are still honoured; see the package.
	_ "github.com/xogtatech/artio-ingest/artio-legacyenv"
)

type optionFlags map[string]string

// version is set at build time via -ldflags "-X main.version=<v>"; it defaults
// to "dev" for plain `go build`.
var version = "dev"

func (o optionFlags) String() string { return "" }
func (o optionFlags) Set(kv string) error {
	i := strings.IndexByte(kv, '=')
	if i < 0 {
		return fmt.Errorf("expected key=value, got %q", kv)
	}
	key, val := strings.TrimSpace(kv[:i]), kv[i+1:]

	// One map, several -O flags: a redefine map needs an entry per view, and
	// storing them under the same key means a plain overwrite keeps only the
	// last one — leaving every other view unselected and silently decoded over
	// every record. Accumulate instead; config splits the lines apart again.
	if accumulates(key) {
		if old, dup := o[key]; dup {
			o[key] = old + "\n" + val
			return nil
		}
	}
	o[key] = val
	return nil
}

// accumulates reports whether repeated -O flags for a key describe one
// collection rather than overriding each other.
func accumulates(key string) bool {
	k := strings.ToLower(strings.TrimSpace(key))
	k = strings.ReplaceAll(k, "-", "_")
	return k == "redefine_segment_id_map"
}

// artioDefaults are the options artio-decode has always behaved as if set,
// on top of mainframeconv's defaults. They seed the option map, so -O wins.
func artioDefaults(merged map[string]string) {
	merged["fast_path"] = fmt.Sprintf("%t", os.Getenv("ARTIO_DECODE_FAST") != "off")
	if v, err := strconv.Atoi(os.Getenv("ARTIO_DECODE_BLOCK_ROWS")); err == nil && v > 0 {
		merged["fast_path_block_rows"] = strconv.Itoa(v)
	}
	switch d := strings.ToLower(strings.TrimSpace(os.Getenv("ARTIO_PARQUET_DICTIONARY"))); d {
	case "off", "text":
		merged["parquet_dictionary"] = d
	}
	merged["parquet_skip"] = "true"
	merged["failed_output"] = "keep"
}

func main() {
	copybookPath := flag.String("copybook", "", "path to the COBOL copybook (required)")
	loadcardPath := flag.String("loadcard", "", "path to a DB2 UNLOAD LOAD control card (schema source, instead of -copybook)")
	dataPath := flag.String("data", "", "path to the EBCDIC data file")
	outPath := flag.String("out", "", "output .parquet path")
	reclenOnly := flag.Bool("reclen-only", false, "print the derived fixed record length and exit")
	emit := flag.String("emit", "parquet", "output mode: parquet | json")
	allowUnimpl := flag.Bool("allow-unimplemented", false, "skip recognized-but-unimplemented options with a warning instead of erroring")
	shards := flag.Int("shards", 1, "parallel shards; when >1, -out is a directory of part-*.parquet")
	byteRange := flag.String("byte-range", "", "convert only byte range START:END (record-aligned)")
	limit := flag.Int("limit", 0, "emit at most N records (-emit json only; 0 = all)")
	indexSlice := flag.String("index-slice", "", "convert only shard I/N (0-based) to -out, for external orchestration")
	targetPartMB := flag.Int("target-part-mb", 0, "when >0, -out is a directory of size-bounded part-*.parquet files")

	// Friendly flags (seed the option map; -O overrides).
	codepage := flag.String("codepage", "cp037", "EBCDIC code page: cp037 | cp1047 | cp273 | cp277 | cp278 | cp280 | cp284 | cp285 | cp297 | cp500 | cp871 | cp1140-cp1149 (ibmNNN or NNN also accepted)")
	format := flag.String("format", "fixed", "record format: fixed | rdw | bdw")
	reclen := flag.Int("reclen", 0, "fixed record length override (0 = derive)")
	compression := flag.String("compression", "snappy", "compression: snappy | zstd | gzip | none")
	trim := flag.Bool("trim", true, "trim trailing spaces/NULs on text fields")
	batch := flag.Int("batch", 8192, "rows per Arrow record batch")

	opts := optionFlags{}
	flag.Var(&opts, "O", "ingestion option as key=value (repeatable)")

	showVersion := flag.Bool("version", false, "print version and exit")

	flag.Parse()

	if *showVersion {
		fmt.Printf("artio-decode %s\n", version)
		return
	}

	if *copybookPath == "" && *loadcardPath == "" {
		fmt.Fprintln(os.Stderr, "error: -copybook or -loadcard is required")
		flag.Usage()
		os.Exit(2)
	}

	// Seed option map from friendly flags, then let -O win.
	merged := map[string]string{
		"ebcdic_code_page":       *codepage,
		"record_format":          friendlyFormat(*format),
		"compression":            *compression,
		"batch":                  fmt.Sprintf("%d", *batch),
		"string_trimming_policy": trimPolicy(*trim),
	}
	if *reclen > 0 {
		merged["record_length"] = fmt.Sprintf("%d", *reclen)
	}
	artioDefaults(merged)
	for k, v := range opts {
		merged[k] = v
	}

	cfg, err := config.FromOptions(merged)
	if err != nil {
		fatal(err)
	}

	// DB2 UNLOAD (LOAD-card schema source) short-circuits the copybook paths.
	if *loadcardPath != "" {
		n, err := convert.RunDB2Files(*loadcardPath, *dataPath, *outPath, cfg)
		if err != nil {
			fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", n, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %d records to %s\n", n, *outPath)
		return
	}

	if *reclenOnly {
		cb, err := os.ReadFile(*copybookPath)
		if err != nil {
			fatal(err)
		}
		n, err := convert.DeriveRecordLength(string(cb))
		if err != nil {
			fatal(err)
		}
		fmt.Printf("record length: %d bytes\n", n)
		return
	}

	if pending := cfg.Pending(); len(pending) > 0 {
		if *allowUnimpl {
			fmt.Fprintf(os.Stderr, "warning: ignoring not-yet-implemented option(s): %s\n", strings.Join(pending, ", "))
		} else {
			fatal(cfg.RequireImplemented())
		}
	}

	if *emit == "json" {
		if *dataPath == "" {
			fmt.Fprintln(os.Stderr, "error: -data is required for -emit json")
			os.Exit(2)
		}
		// -byte-range and -index-slice used to be parsed below this point, so
		// with -emit json they were accepted, produced no error, and did
		// nothing. A sampling caller asking for ten records got the whole file
		// and no indication it had been ignored.
		var start, end int64
		if *byteRange != "" {
			if _, err := fmt.Sscanf(*byteRange, "%d:%d", &start, &end); err != nil {
				fmt.Fprintf(os.Stderr, "error: -byte-range must be START:END: %v\n", err)
				os.Exit(2)
			}
		}
		if *indexSlice != "" {
			fmt.Fprintln(os.Stderr, "error: -index-slice is not supported with -emit json; use -byte-range or -limit")
			os.Exit(2)
		}
		if err := emitJSON(*copybookPath, *dataPath, cfg, start, end, *limit); err != nil {
			fatal(err)
		}
		return
	}

	if *dataPath == "" || *outPath == "" {
		fmt.Fprintln(os.Stderr, "error: -data and -out are required")
		os.Exit(2)
	}

	if *byteRange != "" {
		var start, end int64
		if _, err := fmt.Sscanf(*byteRange, "%d:%d", &start, &end); err != nil {
			fmt.Fprintf(os.Stderr, "error: -byte-range must be START:END: %v\n", err)
			os.Exit(2)
		}
		n, err := convert.RunFilesRange(*copybookPath, *dataPath, *outPath, cfg, start, end)
		if err != nil {
			fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", n, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %d records to %s (byte range %s)\n", n, *outPath, *byteRange)
		return
	}
	if *indexSlice != "" {
		var i, n int
		if _, err := fmt.Sscanf(*indexSlice, "%d/%d", &i, &n); err != nil {
			fmt.Fprintf(os.Stderr, "error: -index-slice must be I/N: %v\n", err)
			os.Exit(2)
		}
		got, err := convert.RunFilesIndexSlice(*copybookPath, *dataPath, *outPath, cfg, i, n)
		if err != nil {
			fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", got, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %d records to %s (slice %s)\n", got, *outPath, *indexSlice)
		return
	}

	if *targetPartMB > 0 {
		cfg.TargetPartMB = *targetPartMB
	}
	if cfg.TargetPartMB > 0 {
		n, err := convert.RunFilesParted(*copybookPath, *dataPath, *outPath, cfg, cfg.TargetPartMB)
		if err != nil {
			fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", n, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %d records to %s (~%d MB parts)\n", n, *outPath, cfg.TargetPartMB)
		return
	}

	if *shards > 1 {
		n, err := convert.RunFilesSharded(*copybookPath, *dataPath, *outPath, cfg, *shards)
		if err != nil {
			fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", n, err)
			os.Exit(1)
		}
		fmt.Printf("wrote %d records to %s (sharded)\n", n, *outPath)
		return
	}

	n, err := convert.RunFilesWithConfig(*copybookPath, *dataPath, *outPath, cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "conversion failed after %d records: %v\n", n, err)
		os.Exit(1)
	}
	fmt.Printf("wrote %d records to %s\n", n, *outPath)
}

func friendlyFormat(f string) string {
	switch strings.ToLower(f) {
	case "rdw":
		return "V"
	case "bdw":
		return "VB"
	default:
		return "F"
	}
}

func trimPolicy(trim bool) string {
	if trim {
		return "right"
	}
	return "none"
}

// emitJSON decodes to JSON on stdout.
//
// start/end bound the bytes read (end == 0 means to EOF) and limit caps the
// records emitted. The bound is applied to the *read*, not after it: a sample of
// a mainframe extract should not pull the whole file through memory to return
// two hundred rows.
func emitJSON(copybookPath, dataPath string, cfg config.Config, start, end int64, limit int) error {
	cb, err := os.ReadFile(copybookPath)
	if err != nil {
		return err
	}
	f, err := os.Open(dataPath)
	if err != nil {
		return err
	}
	defer f.Close()

	format := "fixed"
	switch cfg.RecordFormat {
	case config.FormatRDW:
		format = "rdw"
	case config.FormatBDW:
		format = "bdw"
	case config.FormatASCIIText:
		format = "d"
	}
	codePage := cfg.EBCDICCodePage
	if cfg.Encoding == config.EncodingASCII {
		codePage = "ascii"
		if cfg.AsciiCharset != "" {
			codePage = cfg.AsciiCharset
		}
	}
	var data []byte
	switch {
	case end > start:
		data = make([]byte, end-start)
		n, err := f.ReadAt(data, start)
		if err != nil && err != io.EOF {
			return err
		}
		data = data[:n]
	case limit > 0:
		// A sample reads only as far as its records reach. For fixed
		// framing that is arithmetic on the layout width; for RDW and BDW
		// the descriptors are walked, which costs one pass over the
		// prefix and nothing over the rest of the file. A 6 GB extract
		// sampled for 200 rows used to be read whole.
		if data, err = readRecords(f, string(cb), format, cfg.RecordLength, limit); err != nil {
			return err
		}
	default:
		if data, err = io.ReadAll(f); err != nil {
			return err
		}
	}
	rows, err := canon.DecodeFile(string(cb), data, canon.Options{
		CodePage:             codePage,
		RecordFormat:         format,
		RecordLength:         cfg.RecordLength,
		TrimRight:            cfg.StringTrimming != config.TrimNone && cfg.StringTrimming != config.TrimKeepAll,
		NullDetection:        cfg.ImprovedNullDetection,
		StrictDecimal:        cfg.StrictIntegralPrecision,
		FloatIBM:             cfg.FloatingPointIBM,
		DisplayAlwaysString:  cfg.DisplayPicAlwaysString,
		ODOUseMaxSize:        !cfg.VariableSizeOccurs,
		RecordLengthField:    cfg.RecordLengthField,
		RecordLengthMap:      cfg.RecordLengthMap,
		StrictOverpunch:      cfg.StrictSignOverpunch,
		FieldCodePages:       cfg.FieldCodePages,
		SegmentField:         cfg.SegmentField,
		RedefineSegmentIdMap: cfg.RedefineSegmentIdMap,
		GenerateRecordId:     cfg.GenerateRecordId,
		GenerateRecordBytes:  cfg.GenerateRecordBytes,
		SchemaKeepOriginal:   cfg.SchemaKeepOriginal,
		DropGroupFillers:     cfg.DropGroupFillers,
		DropValueFillers:     cfg.DropValueFillers,
		SegmentIdLevel0:      cfg.SegmentIdLevel0,
		SegmentIdLevel1:      cfg.SegmentIdLevel1,
		SegmentIdPrefix:      cfg.SegmentIdPrefix,
		NonTerminals:         cfg.NonTerminals,
		Debug:                cfg.Debug != "",
		NestChildren:         cfg.NestChildren,
		OnFieldErrorNull:     cfg.OnFieldError == "null",
		OnShort:              cfg.OnShort,
		CorruptFields:        cfg.CorruptFields,
	})
	if err != nil {
		return err
	}
	if limit > 0 && len(rows) > limit {
		rows = rows[:limit]
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(rows)
}

func fatal(err error) {
	fmt.Fprintf(os.Stderr, "error: %v\n", err)
	os.Exit(1)
}

// readRecords returns the bytes holding the first n records of a file.
func readRecords(f *os.File, copybookText, format string, recordLength, n int) ([]byte, error) {
	switch format {
	case "rdw", "bdw":
		return readDescribed(f, format, n)
	}
	width := recordLength
	if width <= 0 {
		roots, err := copybook.ParseAllWithFormat(copybookText, copybook.AutoFormat)
		if err != nil {
			return nil, err
		}
		for _, r := range roots {
			// Spans are assigned by the layout pass, not the parser.
			if err := copybook.Layout(r); err != nil {
				return nil, err
			}
			if w := r.RecordLength(); w > width {
				width = w
			}
		}
	}
	if width <= 0 {
		return io.ReadAll(f)
	}
	buf := make([]byte, width*n)
	got, err := io.ReadFull(f, buf)
	if err != nil && err != io.EOF && err != io.ErrUnexpectedEOF {
		return nil, err
	}
	return buf[:got-got%width], nil
}

// readDescribed walks RDW (and, per block, BDW) descriptors: a 4-byte header
// whose first two bytes are the big-endian length of the record including
// the header. BDW blocks wrap RDW records the same way.
func readDescribed(f *os.File, format string, n int) ([]byte, error) {
	r := bufio.NewReaderSize(f, 1<<20)
	var out []byte
	hdr := make([]byte, 4)
	records := 0
	for records < n {
		if _, err := io.ReadFull(r, hdr); err != nil {
			if err == io.EOF || err == io.ErrUnexpectedEOF {
				break
			}
			return nil, err
		}
		size := int(binary.BigEndian.Uint16(hdr[:2]))
		if size < 4 {
			return nil, fmt.Errorf("%s descriptor with length %d", format, size)
		}
		body := make([]byte, size-4)
		if _, err := io.ReadFull(r, body); err != nil {
			return nil, fmt.Errorf("short %s record: %w", format, err)
		}
		out = append(out, hdr...)
		out = append(out, body...)
		if format == "bdw" {
			// A block holds several records; count them by walking its RDWs.
			for off := 0; off+4 <= len(body); {
				l := int(binary.BigEndian.Uint16(body[off : off+2]))
				if l < 4 {
					break
				}
				records++
				off += l
			}
		} else {
			records++
		}
	}
	return out, nil
}
