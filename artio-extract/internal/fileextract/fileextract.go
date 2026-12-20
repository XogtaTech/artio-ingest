// Package fileextract converts files that are already at rest into the Parquet
// a load step can commit.
//
// This closes the gap a 234-pipeline run found: csv, jsonl and avro sources
// could be discovered, classified, authored and validated, and then had nowhere
// to go. `ingest-only` adds source files to a table unchanged, so a source has
// to already be Parquet, and artio-extract handled only sql, snapshot and
// unload. Fifty-four pipelines with a complete authoring path and no execution
// path.
//
// It belongs here rather than in artio-load. Teaching the loader to read CSV
// would drag the schema read, the digesting and the drift check along with it,
// and it would become an extractor. Reading a source is what an extractor does.
//
// Everything streams. A CSV is read a row at a time and handed on a batch at a
// time, so a file larger than memory is not a special case.
//
// It reads and does not write. Validation, tokenization and the Parquet file
// are the pipeline's stages, shared with every other source.
package fileextract

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/apache/arrow-go/v18/parquet/file"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// BatchSize is how many rows are held before a row group is written. Bounded
// on purpose: the point of this package is that file size does not become
// memory size.
const BatchSize = 50_000

// Format is a source file layout this can read.
type Format string

const (
	CSV     Format = "csv"
	JSONL   Format = "jsonl"
	Avro    Format = "avro"
	Parquet Format = "parquet"
)

// Detect resolves the format of a path.
//
// Extension first, then a content sniff for the ambiguous ones. An explicit
// choice from the caller always wins — a file named .dat can be anything, and
// the operator knows which.
func Detect(path string, override string) (Format, error) {
	if override != "" {
		switch Format(strings.ToLower(override)) {
		case CSV, JSONL, Avro, Parquet:
			return Format(strings.ToLower(override)), nil
		default:
			return "", fmt.Errorf("unknown format %q (csv|jsonl|avro|parquet)", override)
		}
	}
	switch strings.ToLower(filepath.Ext(path)) {
	case ".csv":
		return CSV, nil
	case ".jsonl", ".ndjson":
		return JSONL, nil
	case ".avro":
		return Avro, nil
	case ".parquet", ".pq":
		return Parquet, nil
	}
	return sniff(path)
}

// sniff reads the first bytes and guesses.
func sniff(path string) (Format, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return "", err
	}
	defer f.Close()
	head := make([]byte, 4)
	n, _ := io.ReadFull(f, head)
	switch {
	case n >= 4 && string(head[:4]) == "Obj\x01":
		return Avro, nil
	case n >= 4 && string(head[:4]) == "PAR1":
		return Parquet, nil
	case n >= 1 && (head[0] == '{' || head[0] == '['):
		return JSONL, nil
	}
	return "", fmt.Errorf(
		"cannot tell what %s is from its extension or its first bytes; "+
			"pass -format csv|jsonl|avro|parquet", filepath.Base(path))
}

// Result describes what a conversion produced.
type Result struct {
	Rows    int64
	Columns []string
	// Shards are the files written, when the conversion went through the
	// sharded writer. A straight Parquet copy leaves this empty.
	Shards []pipeline.Shard
}

// Convert reads src, pushes the rows through the given stages and writes
// Parquet to dst.
//
// Every column is written as a string. That is deliberate and worth being
// explicit about: a CSV has no types, and inferring them from a sample means a
// column of digits becomes an integer until the day a row arrives with a
// leading zero or a dash in it. The engines this platform reads from all have
// declared types; a text file does not, and inventing them here would put a
// guess in the contract that drift detection would then enforce.
func Convert(src, dst string, format Format, stages []pipeline.Transform) (*Result, error) {
	return ConvertSharded(src, dst, format, 0, stages, CSVOptions{})
}

// ConvertSharded writes the result as one or more bounded shards.
//
// dst may be a local path or an object URL; with a remote one each shard leaves
// as it completes, so a file larger than the source machine's spare disk is not
// a special case.
func ConvertSharded(src, dst string, format Format, shardBytes int64,
	stages []pipeline.Transform, csvOpts CSVOptions) (*Result, error) {
	if format == Parquet {
		return convertParquet(src, dst, shardBytes, stages)
	}
	r, err := NewReader(src, format, BatchSize, csvOpts)
	if err != nil {
		return nil, err
	}
	defer r.Close()

	sink, _, err := pipeline.SinkForOutput(dst)
	if err != nil {
		return nil, err
	}
	w := pipeline.NewShardedWriter(sink, r.Schema(), shardBytes)
	rows, err := pipeline.Run(r, stages, w)
	if err != nil {
		return nil, err
	}
	return &Result{Rows: rows, Columns: r.src.columns(), Shards: w.Shards()}, nil
}

// convertParquet moves an already-Parquet source to the destination.
//
// With nothing to do it is a copy: the bytes are already in the target format,
// and rewriting them would discard the source's own types and row-group layout
// for no gain.
//
// With stages it cannot be. A copy carries a protected column through
// untouched, so a contract that declares protection would produce a file the
// catalog advertises as protected and that holds the source values — the exact
// failure the tokenize stage exists to prevent. So the file is read and
// rewritten instead, keeping its types.
func convertParquet(src, dst string, shardBytes int64,
	stages []pipeline.Transform) (*Result, error) {
	// A copy is only possible between two local paths. To a remote destination
	// the bytes have to be read and written anyway, so the file goes through
	// the same reader and sink as everything else — still without a local copy.
	if len(stages) == 0 && !strings.Contains(dst, "://") {
		return passthroughParquet(src, dst)
	}
	r, err := NewParquetReader(src, int64(BatchSize))
	if err != nil {
		return nil, err
	}
	defer r.Close()

	sink, _, err := pipeline.SinkForOutput(dst)
	if err != nil {
		return nil, err
	}
	w := pipeline.NewShardedWriter(sink, r.Schema(), shardBytes)
	rows, err := pipeline.Run(r, stages, w)
	if err != nil {
		return nil, err
	}
	cols := make([]string, 0, len(r.Schema().Fields()))
	for _, f := range r.Schema().Fields() {
		cols = append(cols, f.Name)
	}
	return &Result{Rows: rows, Columns: cols, Shards: w.Shards()}, nil
}

func jsonlColumns(src string) ([]string, error) {
	f, err := os.Open(src) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	defer f.Close()

	seen := map[string]struct{}{}
	dec := json.NewDecoder(f)
	for {
		var obj map[string]any
		if err := dec.Decode(&obj); err == io.EOF {
			break
		} else if err != nil {
			return nil, fmt.Errorf("scan for columns: %w", err)
		}
		for k := range obj {
			seen[k] = struct{}{}
		}
	}
	if len(seen) == 0 {
		return nil, fmt.Errorf("%s holds no objects", filepath.Base(src))
	}
	cols := make([]string, 0, len(seen))
	for k := range seen {
		cols = append(cols, k)
	}
	// Sorted so the same file always produces the same schema, and so the
	// fingerprint does not change because a map iterated differently.
	sort.Strings(cols)
	return cols, nil
}

// scalar renders a JSON value as the string this writes.
func scalar(v any) string {
	switch t := v.(type) {
	case string:
		return t
	case bool:
		if t {
			return "true"
		}
		return "false"
	case float64:
		// %v on a float64 gives 1e+06 for 1000000, which is not what was in
		// the file. This keeps integral values integral.
		if t == float64(int64(t)) {
			return fmt.Sprintf("%d", int64(t))
		}
		return strings.TrimRight(strings.TrimRight(fmt.Sprintf("%f", t), "0"), ".")
	default:
		b, err := json.Marshal(v)
		if err != nil {
			return fmt.Sprintf("%v", v)
		}
		return string(b)
	}
}

// passthroughParquet copies an already-Parquet source to the destination and
// describes it from its own footer.
//
// A Parquet file has nothing to convert, but under a push it still has to
// move: the platform runs where the data is and the table reads somewhere
// else, so "already in the target format" decides that the bytes are copied
// rather than rewritten — not that nothing happens.
func passthroughParquet(src, dst string) (*Result, error) {
	if abs, err := filepath.Abs(src); err == nil {
		if dabs, derr := filepath.Abs(dst); derr == nil && abs == dabs {
			// Already where it needs to be; describe it and leave it alone.
			// Copying a file onto itself truncates it.
			return describeParquet(src)
		}
	}
	in, err := os.Open(src) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil { // #nosec G301 -- output directory read by the next stage (loader, shipper or operator); 0755 is deliberate and holds no secret
		return nil, err
	}
	out, err := createPrivate(dst)
	if err != nil {
		return nil, err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return nil, fmt.Errorf("copy %s: %w", filepath.Base(src), err)
	}
	if err := out.Close(); err != nil {
		return nil, err
	}
	return describeParquet(dst)
}

func describeParquet(path string) (*Result, error) {
	f, err := os.Open(path) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
	if err != nil {
		return nil, err
	}
	defer f.Close()
	pf, err := file.NewParquetReader(f)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", filepath.Base(path), err)
	}
	defer pf.Close()
	sch := pf.MetaData().Schema
	cols := make([]string, 0, sch.NumColumns())
	for i := 0; i < sch.NumColumns(); i++ {
		cols = append(cols, sch.Column(i).Name())
	}
	return &Result{Rows: pf.NumRows(), Columns: cols}, nil
}
