// Package fileextract converts files that are already at rest into the Parquet
// a load step can commit.
//
// This closes the gap a 234-pipeline run found: csv, jsonl and avro sources
// could be discovered, classified, authored and validated, and then had nowhere
// to go. `ingest-only` adds source files to a table unchanged, so a source has
// to already be Parquet, and snook-extract handled only sql, snapshot and
// unload. Fifty-four pipelines with a complete authoring path and no execution
// path.
//
// It belongs here rather than in snook-load. Teaching the loader to read CSV
// would drag the schema read, the digesting and the drift check along with it,
// and it would become an extractor. Reading a source is what an extractor does.
//
// Everything streams. A CSV is read a row at a time and written a batch at a
// time, so a file larger than memory is not a special case.
package fileextract

import (
	"encoding/csv"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/hamba/avro/v2/ocf"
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
	f, err := os.Open(path)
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
}

// Convert reads src and writes Parquet to dst.
//
// Every column is written as a string. That is deliberate and worth being
// explicit about: a CSV has no types, and inferring them from a sample means a
// column of digits becomes an integer until the day a row arrives with a
// leading zero or a dash in it. The engines this platform reads from all have
// declared types; a text file does not, and inventing them here would put a
// guess in the contract that drift detection would then enforce.
func Convert(src, dst string, format Format) (*Result, error) {
	switch format {
	case CSV:
		return convertCSV(src, dst)
	case JSONL:
		return convertJSONL(src, dst)
	case Avro:
		return convertAvro(src, dst)
	case Parquet:
		return passthroughParquet(src, dst)
	}
	return nil, fmt.Errorf("unsupported format %q", format)
}

// passthroughParquet copies an already-Parquet source to the destination and
// describes it from its own footer.
//
// A Parquet file has nothing to convert, but under a push it still has to move:
// the platform runs where the data is and the table reads somewhere else, so
// "already in the target format" decides that the bytes are copied rather than
// rewritten — not that nothing happens. Rewriting would also throw away the
// source's types and its row-group layout for no gain.
func passthroughParquet(src, dst string) (*Result, error) {
	if abs, err := filepath.Abs(src); err == nil {
		if dabs, derr := filepath.Abs(dst); derr == nil && abs == dabs {
			// Already where it needs to be; describe it and leave it alone.
			return describeParquet(src)
		}
	}
	in, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return nil, err
	}
	out, err := os.Create(dst)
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
	f, err := os.Open(path)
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

// writer accumulates rows and flushes them as row groups.
type writer struct {
	cols   []string
	schema *arrow.Schema
	fw     *pqarrow.FileWriter
	bld    *array.RecordBuilder
	out    *os.File
	held   int
	rows   int64
}

func newWriter(dst string, cols []string) (*writer, error) {
	fields := make([]arrow.Field, len(cols))
	for i, c := range cols {
		fields[i] = arrow.Field{Name: c, Type: arrow.BinaryTypes.String, Nullable: true}
	}
	schema := arrow.NewSchema(fields, nil)

	f, err := os.Create(dst)
	if err != nil {
		return nil, err
	}
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, f, props, pqarrow.DefaultWriterProps())
	if err != nil {
		f.Close()
		return nil, err
	}
	return &writer{
		cols: cols, schema: schema, fw: fw, out: f,
		bld: array.NewRecordBuilder(memory.NewGoAllocator(), schema),
	}, nil
}

func (w *writer) add(values []string) error {
	return w.addPresent(values, nil)
}

// addPresent writes a row where some columns may be absent rather than empty.
//
// The distinction is not pedantic. A JSONL object that omits a key and one that
// sets it to "" say different things, and flattening them loses the only
// evidence that a field was never provided. CSV has the same problem with short
// rows, and got it right first; this is the same rule applied to both.
func (w *writer) addPresent(values []string, present []bool) error {
	for i := range w.cols {
		b := w.bld.Field(i).(*array.StringBuilder)
		switch {
		case i >= len(values):
			b.AppendNull()
		case present != nil && !present[i]:
			b.AppendNull()
		default:
			b.Append(values[i])
		}
	}
	w.held++
	w.rows++
	if w.held >= BatchSize {
		return w.flush()
	}
	return nil
}

func (w *writer) flush() error {
	if w.held == 0 {
		return nil
	}
	rec := w.bld.NewRecord()
	defer rec.Release()
	if err := w.fw.Write(rec); err != nil {
		return err
	}
	w.held = 0
	return nil
}

func (w *writer) close() error {
	if err := w.flush(); err != nil {
		w.fw.Close()
		w.out.Close()
		return err
	}
	w.bld.Release()
	// pqarrow's writer closes the file it was handed, so closing it again here
	// reports "file already closed" over a conversion that in fact succeeded.
	return w.fw.Close()
}

func convertCSV(src, dst string) (*Result, error) {
	f, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	r := csv.NewReader(f)
	r.ReuseRecord = true
	r.FieldsPerRecord = -1 // ragged rows are handled per row, not refused up front

	header, err := r.Read()
	if err != nil {
		return nil, fmt.Errorf("read header: %w", err)
	}
	cols := append([]string(nil), header...)

	w, err := newWriter(dst, cols)
	if err != nil {
		return nil, err
	}
	for {
		rec, err := r.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			w.close()
			return nil, fmt.Errorf("row %d: %w", w.rows+2, err)
		}
		if err := w.add(rec); err != nil {
			w.close()
			return nil, err
		}
	}
	if err := w.close(); err != nil {
		return nil, err
	}
	return &Result{Rows: w.rows, Columns: cols}, nil
}

func convertJSONL(src, dst string) (*Result, error) {
	// Two passes. The first settles the column set, because a JSONL file is
	// not obliged to give every object the same keys and a Parquet file is
	// obliged to have one schema. Taking the columns from the first line alone
	// would silently drop every field that appears later.
	cols, err := jsonlColumns(src)
	if err != nil {
		return nil, err
	}

	f, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	w, err := newWriter(dst, cols)
	if err != nil {
		return nil, err
	}
	dec := json.NewDecoder(f)
	for {
		var obj map[string]any
		if err := dec.Decode(&obj); err == io.EOF {
			break
		} else if err != nil {
			w.close()
			return nil, fmt.Errorf("row %d: %w", w.rows+1, err)
		}
		values := make([]string, len(cols))
		present := make([]bool, len(cols))
		for i, c := range cols {
			if v, ok := obj[c]; ok && v != nil {
				values[i] = scalar(v)
				present[i] = true
			}
		}
		if err := w.addPresent(values, present); err != nil {
			w.close()
			return nil, err
		}
	}
	if err := w.close(); err != nil {
		return nil, err
	}
	return &Result{Rows: w.rows, Columns: cols}, nil
}

func jsonlColumns(src string) ([]string, error) {
	f, err := os.Open(src)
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

func convertAvro(src, dst string) (*Result, error) {
	f, err := os.Open(src)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	dec, err := ocf.NewDecoder(f)
	if err != nil {
		return nil, fmt.Errorf("open avro: %w", err)
	}

	var w *writer
	var cols []string
	for dec.HasNext() {
		var rec map[string]any
		if err := dec.Decode(&rec); err != nil {
			if w != nil {
				w.close()
			}
			return nil, fmt.Errorf("decode avro: %w", err)
		}
		if w == nil {
			// Avro carries its schema, so the first record settles the columns
			// and every later one has the same shape by construction.
			for k := range rec {
				cols = append(cols, k)
			}
			sort.Strings(cols)
			if w, err = newWriter(dst, cols); err != nil {
				return nil, err
			}
		}
		values := make([]string, len(cols))
		present := make([]bool, len(cols))
		for i, c := range cols {
			if v, ok := rec[c]; ok && v != nil {
				values[i] = scalar(v)
				present[i] = true
			}
		}
		if err := w.addPresent(values, present); err != nil {
			w.close()
			return nil, err
		}
	}
	if err := dec.Error(); err != nil {
		if w != nil {
			w.close()
		}
		return nil, fmt.Errorf("avro: %w", err)
	}
	if w == nil {
		return nil, fmt.Errorf("%s holds no records", filepath.Base(src))
	}
	if err := w.close(); err != nil {
		return nil, err
	}
	return &Result{Rows: w.rows, Columns: cols}, nil
}
