// Package ingest implements artio-load's core logic: schema checks, CDC key
// sets, min/max bounds pruning, and the copy-on-write file rewrite. This
// is deliberately pure arrow-go (the API surface proven across the
// toolchain) — everything iceberg-go lives in internal/ice.
package ingest

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/compute"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
)

// ── Schema check ──────────────────────────────────────────────────────

// CheckSchema compares the extract manifest's field list against the
// table's schema at NAME level (case-insensitive): every manifest column
// must exist on the table. Type systems differ between source descriptors
// and Iceberg types, so v1 checks names and reports counts; type-level
// mapping is a later enhancement.
func CheckSchema(mf []inmanifest.Field, tf []ice.SchemaField) error {
	names := make([]string, 0, len(tf))
	for _, f := range tf {
		names = append(names, f.Name)
	}
	return CheckSchemaNames(mf, names)
}

// CheckSchemaNames performs the format-neutral name-level schema check.
func CheckSchemaNames(mf []inmanifest.Field, tableFields []string) error {
	have := make(map[string]bool, len(tableFields))
	for _, name := range tableFields {
		have[strings.ToUpper(name)] = true
	}
	// TargetName, not Name: the file carries the destination names when the
	// contract renamed a column, and it is the file that has to line up with the
	// table. Checking the source name here would reject every aliased column
	// with "input columns not on table".
	var missing []string
	for _, f := range mf {
		if f.Skip {
			// Not in the file, so not expected on the table. Checking for it
			// would fail every run that skips a column.
			continue
		}
		if !have[strings.ToUpper(f.TargetName())] {
			missing = append(missing, f.TargetName())
		}
	}
	if len(missing) > 0 {
		return fmt.Errorf("input columns not on table: %s", strings.Join(missing, ", "))
	}
	return nil
}

// ── Key sets ──────────────────────────────────────────────────────────

// KeySet is the change batch's merge-key set plus the min/max of the
// FIRST key column (used for file pruning).
type KeySet struct {
	Keys    map[string]struct{}
	KeyCols []string
	// Pruning range on KeyCols[0], in both representations:
	MinStr, MaxStr string
	MinInt, MaxInt int64
	IsInt          bool
	rangeSet       bool

	// Distinct values per key column, and the intervals built from them.
	// The single min/max above describes the batch's extremes; these describe
	// where its keys actually are, which is what decides how much of the table
	// a merge has to rewrite. See shard.go.
	colValues []map[string]struct{}
	ranges    []columnRanges
}

const keySep = "\x00"

// BuildKeySet reads local Parquet batch files and collects composite keys.
func BuildKeySet(paths, keyCols []string) (*KeySet, error) {
	ks := &KeySet{Keys: map[string]struct{}{}, KeyCols: keyCols}
	for _, p := range paths {
		data, err := os.ReadFile(p) // #nosec G304 -- operator-supplied path (CLI flag or contract field); the tool runs with the operator's own permissions and reads only what that user can
		if err != nil {
			return nil, err
		}
		tbl, err := readParquet(data)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", p, err)
		}
		if err := ks.addTable(tbl); err != nil {
			tbl.Release()
			return nil, fmt.Errorf("%s: %w", p, err)
		}
		tbl.Release()
	}
	if len(ks.Keys) == 0 {
		return nil, fmt.Errorf("change batch contains no rows")
	}
	return ks, nil
}

func (ks *KeySet) addTable(tbl arrow.Table) error {
	cols := make([]*arrow.Column, len(ks.KeyCols))
	for i, name := range ks.KeyCols {
		idx := fieldIndex(tbl.Schema(), name)
		if len(idx) == 0 {
			return fmt.Errorf("key column %q not in batch", name)
		}
		cols[i] = tbl.Column(idx[0])
	}
	n := int(tbl.NumRows())
	vals := make([][]string, len(cols))
	for i, c := range cols {
		v, err := columnStrings(c, n)
		if err != nil {
			return fmt.Errorf("key column %q: %w", ks.KeyCols[i], err)
		}
		vals[i] = v
	}
	if ks.colValues == nil {
		ks.colValues = make([]map[string]struct{}, len(cols))
		for i := range ks.colValues {
			ks.colValues[i] = map[string]struct{}{}
		}
	}
	for r := 0; r < n; r++ {
		parts := make([]string, len(cols))
		for i := range cols {
			parts[i] = vals[i][r]
			ks.colValues[i][vals[i][r]] = struct{}{}
		}
		ks.Keys[strings.Join(parts, keySep)] = struct{}{}
		ks.trackRange(vals[0][r])
	}
	return nil
}

// Ranges builds the per-column intervals once, on first use.
//
// A KeySet assembled without reading a batch — by a test, or by any caller that
// only set the min/max pair — still gets the old single-span behaviour rather
// than silently pruning nothing. The improvement is a floor raised, not a
// precondition.
func (ks *KeySet) Ranges() []columnRanges {
	if ks.ranges != nil {
		return ks.ranges
	}
	if ks.colValues != nil {
		ks.ranges = make([]columnRanges, len(ks.colValues))
		for i, vals := range ks.colValues {
			ks.ranges[i] = buildRanges(vals)
		}
		return ks.ranges
	}
	if !ks.rangeSet && ks.MinInt == 0 && ks.MaxInt == 0 && ks.MinStr == "" {
		return nil
	}
	ks.ranges = make([]columnRanges, len(ks.KeyCols))
	if ks.IsInt {
		ks.ranges[0] = columnRanges{isInt: true, present: true,
			intervals: []interval{{loInt: ks.MinInt, hiInt: ks.MaxInt}}}
	} else {
		ks.ranges[0] = columnRanges{present: true,
			intervals: []interval{{loStr: ks.MinStr, hiStr: ks.MaxStr}}}
	}
	return ks.ranges
}

func (ks *KeySet) trackRange(v string) {
	if iv, err := strconv.ParseInt(v, 10, 64); err == nil {
		if !ks.rangeSet {
			ks.IsInt, ks.MinInt, ks.MaxInt = true, iv, iv
		} else if ks.IsInt {
			if iv < ks.MinInt {
				ks.MinInt = iv
			}
			if iv > ks.MaxInt {
				ks.MaxInt = iv
			}
		}
	} else if ks.rangeSet && ks.IsInt {
		ks.IsInt = false // mixed → fall back to string range
	}
	if !ks.rangeSet || v < ks.MinStr {
		ks.MinStr = v
	}
	if !ks.rangeSet || v > ks.MaxStr {
		ks.MaxStr = v
	}
	ks.rangeSet = true
}

// columnStrings renders a column's values as canonical strings.
// Supported key types: integers and strings (artio-extract lands decimals,
// dates and timestamps as strings, so those work as keys too).
func columnStrings(c *arrow.Column, n int) ([]string, error) {
	out := make([]string, 0, n)
	for _, chunk := range c.Data().Chunks() {
		if err := appendColumnStrings(&out, chunk); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// columnStringsFromArray is the same conversion for a single array, which is
// what a record batch hands over.
func columnStringsFromArray(arr arrow.Array, n int) ([]string, error) {
	out := make([]string, 0, n)
	if err := appendColumnStrings(&out, arr); err != nil {
		return nil, err
	}
	return out, nil
}

// appendColumnStrings holds the only copy of the key-type rule.
//
// Two implementations of "what does this key look like as a string" is how the
// chunked path and the streaming path would come to disagree about a merge key
// — the same shape of bug as a manifest disagreeing with the file it describes.
func appendColumnStrings(out *[]string, arr arrow.Array) error {
	for i := 0; i < arr.Len(); i++ {
		if arr.IsNull(i) {
			return fmt.Errorf("NULL merge key at row %d", len(*out))
		}
		switch a := arr.(type) {
		case *array.Int8: // TINYINT
			*out = append(*out, strconv.FormatInt(int64(a.Value(i)), 10))
		case *array.Int16:
			*out = append(*out, strconv.FormatInt(int64(a.Value(i)), 10))
		case *array.Int32:
			*out = append(*out, strconv.FormatInt(int64(a.Value(i)), 10))
		case *array.Int64:
			*out = append(*out, strconv.FormatInt(a.Value(i), 10))
		case *array.String:
			*out = append(*out, a.Value(i))
		case *array.LargeString:
			*out = append(*out, a.Value(i))
		default:
			return fmt.Errorf("unsupported key type %s (use integer or string keys)", arr.DataType())
		}
	}
	return nil
}

// ── Pruning ───────────────────────────────────────────────────────────

// Prune returns the data files whose [lower, upper] bounds on the first
// key column overlap the batch's key range — the files a CoW apply must
// rewrite. Files lacking bounds for the column cannot be pruned and are
// kept (correctness over optimism). Bounds use Iceberg single-value
// binary serialization: int64 = 8-byte little-endian, string = UTF-8.
func Prune(files []ice.DataFileInfo, ks *KeySet) (affected []ice.DataFileInfo, prunedCount int) {
	ranges := ks.Ranges()
	for _, f := range files {
		if pruneFile(f, ks, ranges) {
			prunedCount++
			continue
		}
		affected = append(affected, f)
	}
	return affected, prunedCount
}

// pruneFile reports whether a file can be left alone.
//
// It is excluded the moment any one key column proves the batch cannot touch
// it — the columns are ANDed in a composite key, so disagreeing on one is
// enough. Only the first column was consulted before, which meant a key like
// (tenant, id) pruned on tenant and never looked at the id that would actually
// have separated the shards.
//
// A column the file has no bounds for excludes nothing, and a file with no
// usable bounds at all is always rewritten. Both are the safe direction: the
// cost of keeping a file is a needless rewrite, the cost of dropping one is
// rows that should have been superseded surviving.
func pruneFile(f ice.DataFileInfo, ks *KeySet, ranges []columnRanges) bool {
	for i, col := range ks.KeyCols {
		if i >= len(ranges) || !ranges[i].present {
			continue
		}
		lo, hasLo := f.Lower[col]
		hi, hasHi := f.Upper[col]
		if !hasLo || !hasHi {
			continue
		}
		if ranges[i].isInt {
			if len(lo) != 8 || len(hi) != 8 {
				continue
			}
			fLo := int64(binary.LittleEndian.Uint64(lo)) // #nosec G115 -- Iceberg stores long bounds as little-endian two's complement; this reinterpretation is the decoding
			fHi := int64(binary.LittleEndian.Uint64(hi)) // #nosec G115 -- Iceberg stores long bounds as little-endian two's complement; this reinterpretation is the decoding
			if !ranges[i].overlaps(fLo, fHi, "", "") {
				return true
			}
			continue
		}
		if !ranges[i].overlaps(0, 0, string(lo), string(hi)) {
			return true
		}
	}
	return false
}

// ── Copy-on-write rewrite ─────────────────────────────────────────────

// RewriteDrop reads a Parquet data file, drops every row whose composite key is
// in the batch key set, and returns the rewritten bytes plus (kept, dropped)
// row counts. dropped==0 means the file was a pruning false positive and need
// not be replaced. kept==0 means the file is fully superseded: delete it
// without a replacement.
//
// # Memory
//
// This streams by record batch rather than materialising the file.
//
// The earlier version read the whole file into an Arrow table, built a key
// string for every row, then produced a second full table through
// compute.FilterTable — so peak memory was roughly twice the decoded file plus
// a string per row, on a decoded size that is itself several times the
// compressed bytes. A copy-on-write merge is obliged to rewrite the files
// holding superseded rows; it is not obliged to hold one in memory, and
// Parquet's row groups are exactly the seam for not doing so.
//
// What remains resident is one batch, its filtered copy, and the output buffer.
// The output is still assembled in memory because the caller hands the bytes to
// the table's FileIO; streaming that too would mean writing through the
// destination writer, which is a change in the ice package rather than here.
func RewriteDrop(ctx context.Context, data []byte, ks *KeySet) (out []byte, kept, dropped int64, err error) {
	pf, err := file.NewParquetReader(bytes.NewReader(data))
	if err != nil {
		return nil, 0, 0, fmt.Errorf("open parquet: %w", err)
	}
	defer pf.Close()

	mem := memory.NewGoAllocator()
	fr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{
		// One row group at a time. The writer's default is 64Ki rows, so this
		// keeps the working set to about that regardless of file size.
		BatchSize: 64 * 1024,
	}, mem)
	if err != nil {
		return nil, 0, 0, fmt.Errorf("arrow reader: %w", err)
	}

	schema, err := fr.Schema()
	if err != nil {
		return nil, 0, 0, fmt.Errorf("schema: %w", err)
	}
	// Resolve the key columns once, against the schema, so a missing key is an
	// error before any data is read rather than part way through.
	keyIdx := make([]int, len(ks.KeyCols))
	for i, name := range ks.KeyCols {
		idx := fieldIndex(schema, name)
		if len(idx) == 0 {
			return nil, 0, 0, fmt.Errorf("key column %q not in data file", name)
		}
		keyIdx[i] = idx[0]
	}

	rr, err := fr.GetRecordReader(ctx, nil, nil)
	if err != nil {
		return nil, 0, 0, fmt.Errorf("record reader: %w", err)
	}
	defer rr.Release()

	var buf bytes.Buffer
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(schema, &buf, props, pqarrow.DefaultWriterProps())
	if err != nil {
		return nil, 0, 0, err
	}

	parts := make([]string, len(ks.KeyCols))
	for {
		rec, readErr := rr.Read()
		if readErr == io.EOF {
			break
		}
		if readErr != nil {
			_ = fw.Close()
			return nil, 0, 0, fmt.Errorf("read batch: %w", readErr)
		}

		n := int(rec.NumRows())
		keyVals := make([][]string, len(keyIdx))
		for i, col := range keyIdx {
			v, convErr := columnStringsFromArray(rec.Column(col), n)
			if convErr != nil {
				rec.Release()
				_ = fw.Close()
				return nil, 0, 0, convErr
			}
			keyVals[i] = v
		}

		mb := array.NewBooleanBuilder(mem)
		batchDropped := int64(0)
		for r := 0; r < n; r++ {
			for i := range keyIdx {
				parts[i] = keyVals[i][r]
			}
			_, hit := ks.Keys[strings.Join(parts, keySep)]
			mb.Append(!hit)
			if hit {
				batchDropped++
			} else {
				kept++
			}
		}
		dropped += batchDropped
		mask := mb.NewBooleanArray()
		mb.Release()

		var toWrite arrow.Record
		if batchDropped == 0 {
			toWrite = rec
			toWrite.Retain()
		} else {
			filtered, filterErr := compute.FilterRecordBatch(ctx, rec, mask,
				compute.DefaultFilterOptions())
			if filterErr != nil {
				mask.Release()
				rec.Release()
				_ = fw.Close()
				return nil, 0, 0, fmt.Errorf("filter: %w", filterErr)
			}
			toWrite = filtered
		}
		mask.Release()
		rec.Release()

		if toWrite.NumRows() > 0 {
			if writeErr := fw.Write(toWrite); writeErr != nil {
				toWrite.Release()
				_ = fw.Close()
				return nil, 0, 0, fmt.Errorf("write rewritten file: %w", writeErr)
			}
		}
		toWrite.Release()
	}

	if err := fw.Close(); err != nil {
		return nil, 0, 0, err
	}
	if dropped == 0 {
		// Pruning false positive: the caller leaves the original in place, so
		// the bytes just written are discarded rather than committed.
		return nil, kept, 0, nil
	}
	return buf.Bytes(), kept, dropped, nil
}

func readParquet(data []byte) (arrow.Table, error) {
	pf, err := file.NewParquetReader(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("open parquet: %w", err)
	}
	fr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.NewGoAllocator())
	if err != nil {
		return nil, fmt.Errorf("arrow reader: %w", err)
	}
	tbl, err := fr.ReadTable(context.Background())
	if err != nil {
		return nil, fmt.Errorf("read table: %w", err)
	}
	return tbl, nil
}

// fieldIndex resolves a column by name, ignoring case.
//
// Engines disagree about the case of an identifier and none of them is wrong.
// Oracle folds unquoted names to upper case, so a table created as
// encounter_id extracts to a Parquet file holding ENCOUNTER_ID, while the
// contract's merge key still reads encounter_id — and the merge failed with
// `key column "encounter_id" not in batch` against a file that plainly had it.
//
// The rest of this platform already settled the question: Fingerprint
// canonicalises to upper case and CheckSchemaNames compares case-insensitively.
// Key resolution was the one place still matching byte for byte, which made
// Oracle and DB2 sources unloadable for a reason that looked like a missing
// column.
func fieldIndex(schema *arrow.Schema, name string) []int {
	if idx := schema.FieldIndices(name); len(idx) > 0 {
		return idx
	}
	for i, f := range schema.Fields() {
		if strings.EqualFold(f.Name, name) {
			return []int{i}
		}
	}
	return nil
}
