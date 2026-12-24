// Parallel partitioned extraction: Spark-JDBC-style numeric range
// partitioning, one worker per partition, each on its own connection with
// its own Arrow builder and Parquet part file. Multicore where it counts —
// the Arrow build + Snappy encode per worker is the CPU side; the extra
// connections are the throughput side.
//
// HONEST CAVEAT (inherent to parallel JDBC everywhere, Spark included):
// N workers = N independent transactions, so there is NO single consistent
// snapshot. Extracting a table that is being modified can miss or
// duplicate rows across range boundaries. Extract from quiesced/stable
// sources, or partition on an immutable key, when exactness matters.
package sqlextract

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// PartResult is one worker's output, recorded per part in the manifest.
type PartResult struct {
	Path  string
	Rows  int
	Query string
}

// ExtractParallel splits query into parts ranges over partCol and runs
// them concurrently, writing part-NNNNN.parquet files under outDir.
// Returns total rows, per-part results (index-ordered), and the manifest
// field list (from the first completed part; all parts share the query
// shape, hence the schema).
//
// partCol must be a numeric (integer) column of the query's result. Rows
// where partCol IS NULL are captured by worker 0's predicate.
func ExtractParallel(db *sql.DB, query, partCol, outDir string, parts, batchSize int, forced Strategy,
	stages []pipeline.Transform, opts ...Option) (int, []PartResult, []manifest.Field, error) {
	if parts < 1 {
		return 0, nil, nil, fmt.Errorf("parts must be >= 1")
	}
	if partCol == "" {
		return 0, nil, nil, fmt.Errorf("parallel extraction requires a partition column")
	}
	// 0750: each part file is written 0600, so other users had nothing to read.
	if err := os.MkdirAll(outDir, 0o750); err != nil {
		return 0, nil, nil, err
	}
	// Every SQL site below takes the column as the dialect must read it: a
	// name the dialect would fold to another case is quoted, and one it would
	// not is left exactly as it arrived.
	o := applyOptions(opts)
	partCol = QuoteIdent(o.dialect, partCol)

	// Ask the source what the column looks like before deciding how to cut it.
	// Equal-width ranges are right only for a dense key; on a sparse or skewed
	// one they produce partitions that read nothing while one worker does the
	// whole job, and the run is as slow as a serial read while holding N
	// connections open.
	analysis, err := Analyze(context.Background(), db, query, partCol, parts)
	if err != nil {
		return 0, nil, nil, err
	}
	strategy := ChooseStrategy(analysis, forced)
	boundaries, err := Boundaries(analysis, parts, strategy, dialectOf(db))
	if err != nil {
		return 0, nil, nil, err
	}
	parts = len(boundaries)

	// One connection per worker; cap the pool accordingly.
	db.SetMaxOpenConns(parts)
	db.SetMaxIdleConns(parts)

	results := make([]PartResult, len(boundaries))
	var (
		wg       sync.WaitGroup
		mu       sync.Mutex
		firstErr error
		fields   []manifest.Field
		total    int
	)
	for i, b := range boundaries {
		wg.Add(1)
		go func(i int, b Boundary) {
			defer wg.Done()
			partPath := filepath.Join(outDir, fmt.Sprintf("part-%05d.parquet", i))
			// Literal bounds only. A window function here would turn one
			// parallel read into N concurrent full-table sorts against the
			// source, which is usually somebody's production database — the
			// percentiles were computed once, during analysis.
			var q string
			if b.Where != "" {
				// Wrap the base query so the predicate applies to its result
				// shape — works identically for -query and -from-table.
				// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); b.Where is from predicate/nullSafeAll: the QuoteIdent'd -partition-column with integer literals from Analyze
				q = fmt.Sprintf("SELECT * FROM (%s) artio_extract_t WHERE %s", query, b.Where)
			} else {
				q = Paginate(query, b.OrderBy, b.Offset, b.Fetch, dialectOf(db))
			}
			// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- q is the MAX(col) statement built on the line above from the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
			rows, err := db.Query(q)
			if err != nil {
				setErr(&mu, &firstErr, fmt.Errorf("part %d query: %w", i, err))
				return
			}
			defer rows.Close()
			n, f, _, err := RunTo(rows, partPath, batchSize, stages, append(opts[:len(opts):len(opts)], withSource(db))...)
			if err != nil {
				setErr(&mu, &firstErr, fmt.Errorf("part %d: %w", i, err))
				return
			}
			mu.Lock()
			results[i] = PartResult{Path: partPath, Rows: n, Query: q}
			total += n
			if fields == nil {
				fields = f
			}
			mu.Unlock()
		}(i, b)
	}
	wg.Wait()
	if firstErr != nil {
		return total, results, fields, firstErr
	}
	return total, results, fields, nil
}

func setErr(mu *sync.Mutex, dst *error, err error) {
	mu.Lock()
	if *dst == nil {
		*dst = err
	}
	mu.Unlock()
}

// rangePredicates splits [lo, hi] into n contiguous ranges. Part 0 also
// captures NULL partition keys; the last range is inclusive of hi.
func rangePredicates(col string, lo, hi int64, n int) ([]string, error) {
	if hi < lo {
		return nil, fmt.Errorf("partition bounds inverted: min=%d max=%d", lo, hi)
	}
	span := hi - lo
	if span < 0 { // int64 overflow (min extremely negative, max extremely positive)
		return nil, fmt.Errorf("partition range too wide for int64 arithmetic; narrow the query or choose another column")
	}
	if int64(n) > span+1 {
		n = int(span + 1) // more parts than distinct possible values is pointless
	}
	width := span / int64(n)
	preds := make([]string, n)
	start := lo
	for i := 0; i < n; i++ {
		end := start + width
		last := i == n-1
		var p string
		if last {
			p = fmt.Sprintf("(%s >= %d AND %s <= %d)", col, start, col, hi)
		} else {
			p = fmt.Sprintf("(%s >= %d AND %s < %d)", col, start, col, end+1)
			start = end + 1
		}
		if i == 0 {
			p = fmt.Sprintf("(%s OR %s IS NULL)", p, col)
		}
		preds[i] = p
	}
	return preds, nil
}

// BoundKind says how a watermark column's values are compared, and so how a
// bound on it is written.
type BoundKind int

const (
	BoundValue   BoundKind = iota // a number, or a date or time with no zone
	BoundText                     // text, ordered by its characters
	BoundInstant                  // a time with a zone
)

// InstantLayout is how the watermark of a BoundInstant column is recorded: in
// UTC, the offset spelled out. Versions before v1.8.4 wrote "Z" or the
// extracting host's own offset, which is how theirs are told apart.
const InstantLayout = "2006-01-02T15:04:05.999999999+00:00"

// instantTypes are the drivers' names for the types that hold an instant:
// Postgres, SQL Server, and Oracle's WITH TIME ZONE and WITH LOCAL TIME ZONE.
var instantTypes = map[string]bool{
	"TIMESTAMPTZ": true, "DATETIMEOFFSET": true, "TIMESTAMPTZ_DTY": true, "TIMESTAMPLTZ_DTY": true,
}

// MaxValue returns MAX(col) over the query's result as its exact textual
// form (valid=false when the result is empty or all-NULL). Used to pin the
// watermark upper bound BEFORE extraction begins.
//
// BoundText reports that the database handed the value back as a string rather
// than a time or a number: the column holds text, and a bound on it must be
// compared as that text. An ISO timestamp kept in a VARCHAR ("…T21:12:00")
// is ordered by its characters, so rewriting it as a timestamp literal
// ("… 21:12:00") moves the bound: every row later on the same day sorts
// after it.
func MaxValue(db *sql.DB, query, col string) (v string, valid bool, kind BoundKind, err error) {
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is -watermark-column (or the -since manifest's column) after QuoteIdent in runSQL
	q := fmt.Sprintf("SELECT MAX(%s) FROM (%s) artio_extract_w", col, query) // #nosec G201 -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is -watermark-column (or the -since manifest's column) after QuoteIdent in runSQL
	var raw any
	// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- q is the MAX(col) statement built on the line above from the author's -query/-from-table SQL (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	rows, err := db.Query(q)
	if err != nil {
		return "", false, BoundValue, fmt.Errorf("max(%s): %w", col, err)
	}
	defer rows.Close()
	cts, err := rows.ColumnTypes()
	if err != nil {
		return "", false, BoundValue, fmt.Errorf("max(%s): %w", col, err)
	}
	if len(cts) == 1 && instantTypes[strings.ToUpper(cts[0].DatabaseTypeName())] {
		kind = BoundInstant
	}
	if !rows.Next() {
		if err := rows.Err(); err != nil {
			return "", false, kind, fmt.Errorf("max(%s): %w", col, err)
		}
		return "", false, kind, nil
	}
	if err := rows.Scan(&raw); err != nil {
		return "", false, kind, fmt.Errorf("max(%s): %w", col, err)
	}
	// Close reports what a driver learns only at the end of the result.
	if err := rows.Close(); err != nil {
		return "", false, kind, fmt.Errorf("max(%s): %w", col, err)
	}
	switch x := raw.(type) {
	case nil:
		return "", false, kind, nil
	case string:
		return x, true, BoundText, nil
	case []byte:
		return string(x), true, BoundText, nil
	case time.Time:
		if kind == BoundInstant {
			return x.UTC().Format(InstantLayout), true, kind, nil
		}
		// What scanning into a string gave before: the same instant, RFC 3339.
		return x.Format(time.RFC3339Nano), true, BoundValue, nil
	default:
		return fmt.Sprint(x), true, BoundValue, nil
	}
}
