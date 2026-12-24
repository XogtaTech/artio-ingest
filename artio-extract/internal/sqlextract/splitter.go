package sqlextract

import (
	"context"
	"database/sql"
	"fmt"
	"math"
	"strings"
)

// Choosing where to cut a table for parallel reads.
//
// Splitting a table into equal-width ranges of the key is correct only when the
// key is dense. Surrogate keys with gaps, claim ids clustered by year, anything
// backfilled — all of them produce partitions that are mostly empty while one
// worker does the whole job, and the run is then as slow as a serial one while
// holding N connections open.
//
// Three strategies, chosen from what the column actually looks like:
//
//   range       equal-width bounds. Cheapest, and right when the key is dense.
//   ntile       percentile bounds, for a skewed numeric key.
//   pagination  row-number windows, for a key that is not numeric at all —
//               which is most mainframe extracts.
//
// # The rule that matters
//
// Every per-partition read uses literal bounds. Percentiles are computed once,
// in the analysis phase, and never inside a per-partition query. Embedding a
// window function in each partition's WHERE turns one parallel read into N
// concurrent full-table sorts against a source that is usually somebody's
// production OLTP database — the pathology this design exists to avoid.
//
// Boundary generation is pure: analysis in, bounds out, no database. The one
// step that touches the source is Analyze.

// Strategy is how a table gets cut up.
type Strategy string

const (
	StrategyRange      Strategy = "range"
	StrategyNTile      Strategy = "ntile"
	StrategyPagination Strategy = "pagination"
)

// DenseEnough is the density below which equal-width ranges stop producing
// balanced partitions. Conservative on purpose: an imbalanced range split still
// works, whereas a needless pagination split costs an ORDER BY.
const DenseEnough = 0.5

// Analysis is what the source says about the partition column.
type Analysis struct {
	Column string

	// Numeric reports whether the column can be arithmetically divided. A
	// non-numeric column cannot be range-split at all, however ordered it is.
	Numeric bool

	Min, Max      int64
	HasBounds     bool
	DistinctCount int64
	HasDistinct   bool
	TotalRows     int64

	// Percentiles are the interior cut points for an ntile split, already
	// computed. Empty means the analysis did not gather them, and the splitter
	// falls back to range rather than issuing them per partition.
	Percentiles []int64
}

// Density is distinct values over the span they occupy: 1.0 for a gapless
// sequence, near zero for a handful of ids scattered across a wide range.
func (a Analysis) Density() (float64, bool) {
	if !a.Numeric || !a.HasBounds || !a.HasDistinct {
		return 0, false
	}
	span := a.Max - a.Min + 1
	if span <= 0 {
		return 0, false
	}
	return math.Min(1, float64(a.DistinctCount)/float64(span)), true
}

// Unique reports whether no two rows share a value of the column, NULL
// included, which is what row-number windows need.
func (a Analysis) Unique() bool {
	return a.HasDistinct && a.DistinctCount == a.TotalRows
}

// IsDense reports whether an equal-width split will balance.
func (a Analysis) IsDense() bool {
	d, ok := a.Density()
	return ok && d >= DenseEnough
}

// ChooseStrategy picks how to split, or honours a forced choice.
func ChooseStrategy(a Analysis, forced Strategy) Strategy {
	if forced != "" {
		return forced
	}
	if !a.Numeric {
		// Ordered but not divisible — dates as text, composite keys, anything
		// from a mainframe. Row numbers are the only even cut available.
		return StrategyPagination
	}
	if !a.HasBounds {
		return StrategyPagination
	}
	if a.IsDense() {
		return StrategyRange
	}
	if len(a.Percentiles) > 0 {
		return StrategyNTile
	}
	// Skewed, and nobody gathered percentiles. A slightly lopsided range split
	// beats failing, and it beats pagination's sort.
	return StrategyRange
}

// Boundary is one worker's read specification.
//
// Where is a literal predicate. For pagination it is empty and the worker uses
// OrderBy with Offset and Fetch instead.
type Boundary struct {
	ID      int
	Where   string
	OrderBy string
	Offset  int64
	Fetch   int64
}

// Boundaries computes the cut points. Pure: no database access, so the
// arithmetic that decides how balanced a run is can be tested directly.
func Boundaries(a Analysis, n int, strategy Strategy, dialect string) ([]Boundary, error) {
	if n < 1 {
		return nil, fmt.Errorf("parts must be >= 1")
	}
	if n == 1 {
		return []Boundary{{ID: 0, Where: nullSafeAll(a.Column)}}, nil
	}
	switch strategy {
	case StrategyRange:
		return rangeBoundaries(a, n)
	case StrategyNTile:
		return ntileBoundaries(a, n)
	case StrategyPagination:
		return paginationBoundaries(a, n, dialect)
	}
	return nil, fmt.Errorf("unknown strategy %q", strategy)
}

// nullSafeAll is the single-partition predicate: everything, NULLs included.
func nullSafeAll(col string) string {
	return fmt.Sprintf("%s IS NOT NULL OR %s IS NULL", col, col)
}

func rangeBoundaries(a Analysis, n int) ([]Boundary, error) {
	if !a.HasBounds {
		return nil, fmt.Errorf("range split needs min and max for %s", a.Column)
	}
	span := a.Max - a.Min + 1
	if span < int64(n) {
		// Fewer values than workers. Asking for eight partitions over three ids
		// produces five that read nothing and hold a connection while doing it.
		n = int(span)
		if n < 1 {
			n = 1
		}
	}
	width := span / int64(n)
	if width < 1 {
		width = 1
	}

	out := make([]Boundary, 0, n)
	for i := 0; i < n; i++ {
		lo := a.Min + int64(i)*width
		hi := lo + width - 1
		if i == n-1 {
			hi = a.Max
		}
		out = append(out, Boundary{ID: i, Where: predicate(a.Column, lo, hi, i == 0)})
	}
	return out, nil
}

func ntileBoundaries(a Analysis, n int) ([]Boundary, error) {
	if len(a.Percentiles) == 0 {
		return nil, fmt.Errorf("ntile split needs percentiles for %s", a.Column)
	}
	// Interior cut points only; the ends come from min and max.
	cuts := append([]int64{a.Min}, a.Percentiles...)
	cuts = append(cuts, a.Max)

	out := make([]Boundary, 0, len(cuts)-1)
	for i := 0; i < len(cuts)-1; i++ {
		lo, hi := cuts[i], cuts[i+1]
		if i > 0 {
			lo++ // half-open, so a value on a boundary lands in exactly one part
		}
		if lo > hi {
			continue // duplicate percentile: a value dense enough to fill a bucket
		}
		out = append(out, Boundary{
			ID: len(out), Where: predicate(a.Column, lo, hi, len(out) == 0),
		})
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("percentiles for %s produced no usable ranges", a.Column)
	}
	return out, nil
}

func paginationBoundaries(a Analysis, n int, dialect string) ([]Boundary, error) {
	if a.TotalRows <= 0 {
		return nil, fmt.Errorf("pagination split needs a row count for %s", a.Column)
	}
	per := a.TotalRows / int64(n)
	if per < 1 {
		per = 1
		n = int(a.TotalRows)
	}
	out := make([]Boundary, 0, n)
	for i := 0; i < n; i++ {
		offset := int64(i) * per
		fetch := per
		if i == n-1 {
			fetch = a.TotalRows - offset
		}
		if fetch <= 0 {
			break
		}
		out = append(out, Boundary{
			ID: i, OrderBy: a.Column, Offset: offset, Fetch: fetch,
		})
	}
	return out, nil
}

// predicate renders one range as literal bounds.
//
// The first partition also claims the NULLs. They have to go somewhere — a row
// whose partition key is NULL is still a row — and giving them to a fixed
// partition keeps the split deterministic.
func predicate(col string, lo, hi int64, takesNulls bool) string {
	p := fmt.Sprintf("%s >= %d AND %s <= %d", col, lo, col, hi)
	if takesNulls {
		return fmt.Sprintf("(%s) OR %s IS NULL", p, col)
	}
	return p
}

// Paginate renders a pagination boundary for a dialect.
//
// Spelled differently everywhere, and a wrong guess is a full scan rather than
// an error — the same trap as row limits.
func Paginate(query, orderBy string, offset, fetch int64, dialect string) string {
	base := fmt.Sprintf("SELECT * FROM (%s) artio_page ORDER BY %s", query, orderBy)
	switch strings.ToLower(dialect) {
	case "sqlserver", "oracle", "db2":
		return fmt.Sprintf("%s OFFSET %d ROWS FETCH NEXT %d ROWS ONLY", base, offset, fetch)
	default:
		return fmt.Sprintf("%s LIMIT %d OFFSET %d", base, fetch, offset)
	}
}

// Analyze asks the source about the partition column.
//
// One round trip for the bounds and the counts. Percentiles are a second, and
// only when the column turns out to be skewed enough to need them — computing
// them for a dense key is work nobody uses.
func Analyze(ctx context.Context, db *sql.DB, query, col string, parts int) (Analysis, error) {
	a := Analysis{Column: col}

	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is -partition-column after QuoteIdent in ExtractParallel
	stats := fmt.Sprintf( // #nosec G201 -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is -partition-column after QuoteIdent in ExtractParallel
		"SELECT MIN(%s), MAX(%s), COUNT(DISTINCT %s), COUNT(*) FROM (%s) artio_stats",
		col, col, col, query)
	var lo, hi, distinct, total sql.NullInt64
	// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- stats is the MIN/MAX/COUNT statement built above from the author's -query/-from-table SQL and the QuoteIdent'd -partition-column (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	if err := db.QueryRowContext(ctx, stats).Scan(&lo, &hi, &distinct, &total); err != nil {
		// Not fatal on its own: a non-numeric column fails MIN/MAX on some
		// engines, and pagination is the answer for those anyway.
		if rows, cErr := countOnly(ctx, db, query); cErr == nil {
			a.TotalRows = rows
			// Without an answer (a type with no equality) it is not unique.
			// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- query and col as in stats above, the author's own SQL and the QuoteIdent'd column
			err := db.QueryRowContext(ctx, fmt.Sprintf( // #nosec G201 -- as stats above
				"SELECT COUNT(DISTINCT %s) FROM (%s) artio_distinct", col, query)).Scan(&a.DistinctCount)
			a.HasDistinct = err == nil
			return a, nil
		}
		return a, fmt.Errorf("analyze %s: %w", col, err)
	}

	a.Numeric = lo.Valid || hi.Valid
	if lo.Valid && hi.Valid {
		a.Min, a.Max, a.HasBounds = lo.Int64, hi.Int64, true
	}
	if distinct.Valid {
		a.DistinctCount, a.HasDistinct = distinct.Int64, true
	}
	if total.Valid {
		a.TotalRows = total.Int64
	}

	// Percentiles only when a range split would be lopsided, and only once.
	if a.Numeric && a.HasBounds && !a.IsDense() && parts > 1 {
		if p, err := percentiles(ctx, db, query, col, parts); err == nil {
			a.Percentiles = p
		}
		// A failure here is not fatal — ChooseStrategy falls back to range.
	}
	return a, nil
}

func countOnly(ctx context.Context, db *sql.DB, query string) (int64, error) {
	var n sql.NullInt64
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query, go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); wrapped only in SELECT COUNT(*)
	err := db.QueryRowContext(ctx,
		fmt.Sprintf("SELECT COUNT(*) FROM (%s) artio_count", query)).Scan(&n)
	if err != nil {
		return 0, err
	}
	return n.Int64, nil
}

// percentiles returns the interior cut points, computed in one query.
//
// NTILE over the whole result once, taking each bucket's maximum. This is the
// expensive statement in the whole design and it runs exactly one time; the
// per-partition reads that follow carry only literals.
func percentiles(ctx context.Context, db *sql.DB, query, col string, parts int) ([]int64, error) {
	// #nosec G201 -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is the QuoteIdent'd -partition-column and parts the -parallel integer
	// nosemgrep: go.lang.security.audit.database.string-formatted-query.string-formatted-query -- query is the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); col is the QuoteIdent'd -partition-column and parts the -parallel integer
	stmt := fmt.Sprintf(`
		SELECT MAX(%s) AS cut FROM (
			SELECT %s, NTILE(%d) OVER (ORDER BY %s) AS bucket
			  FROM (%s) artio_ntile_src
			 WHERE %s IS NOT NULL
		) artio_ntile
		GROUP BY bucket
		ORDER BY bucket`, col, col, parts, col, query, col)

	// nosemgrep: go.lang.security.audit.sqli.gosql-sqli.gosql-sqli -- stmt is the NTILE statement built above from the author's -query/-from-table SQL, the QuoteIdent'd -partition-column and an integer (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	rows, err := db.QueryContext(ctx, stmt)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var cuts []int64
	for rows.Next() {
		var v sql.NullInt64
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		if v.Valid {
			cuts = append(cuts, v.Int64)
		}
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	// The last bucket's maximum is the column maximum, which the caller
	// already has as the closing bound.
	if len(cuts) > 0 {
		cuts = cuts[:len(cuts)-1]
	}
	return cuts, nil
}
