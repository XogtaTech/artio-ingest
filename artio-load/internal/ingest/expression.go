package ingest

import (
	"fmt"
	"sort"
	"strconv"
	"strings"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
)

// Expressing "these rows are superseded" as an Iceberg predicate.
//
// The copy-on-write path in this package finds superseded rows itself and
// rewrites the files holding them. Iceberg can do that work instead — and can
// do it as merge-on-read, writing small delete files rather than rewriting data
// — but only if the batch's keys are handed over as a boolean expression rather
// than as a set this package walks.
//
// Which mode Iceberg then uses is the table's decision, not ours: it reads
// `write.delete.mode` and picks copy-on-write or merge-on-read accordingly. A
// table that has chosen copy-on-write should keep getting it.

// MaxExpressionKeys caps how large a delete predicate this will build.
//
// A single-column key becomes one IsIn with a set behind it, which stays cheap.
// A composite key becomes a disjunction of conjunctions — two expression nodes
// per key — and every one of them is evaluated against every candidate row. Past
// some size the rewrite this replaces is simply faster, and quietly building a
// two-hundred-thousand-node predicate would turn a merge into a mystery.
const MaxExpressionKeys = 10_000

// ErrTooManyKeys means the batch is larger than a composite-key predicate can
// sensibly express. The caller falls back to the rewrite.
var ErrTooManyKeys = fmt.Errorf("batch exceeds %d keys for a composite-key predicate", MaxExpressionKeys)

// DeleteExpression builds the predicate matching every row the batch
// supersedes.
//
// intCols says which key columns hold integers, because the key set stores
// every value as a string and Iceberg needs a typed literal — comparing an
// int64 column against the string "42" matches nothing, silently.
func DeleteExpression(ks *KeySet, intCols map[string]bool) (iceberg.BooleanExpression, error) {
	if len(ks.Keys) == 0 {
		return nil, fmt.Errorf("empty key set")
	}
	if len(ks.KeyCols) == 1 {
		return singleColumn(ks, intCols[ks.KeyCols[0]])
	}
	if len(ks.Keys) > MaxExpressionKeys {
		return nil, ErrTooManyKeys
	}
	return composite(ks, intCols)
}

// singleColumn builds one IsIn, which is the case worth optimising: Iceberg
// evaluates it against a set rather than a chain of comparisons, so it stays
// usable at batch sizes where a disjunction would not.
func singleColumn(ks *KeySet, isInt bool) (iceberg.BooleanExpression, error) {
	col := ks.KeyCols[0]
	ref := iceberg.Reference(col)

	// Sorted for a reproducible build order. It does not make the rendered
	// predicate stable: iceberg-go holds set literals in a Go map, so IsIn's
	// String() varies run to run however the values arrive. The predicate is
	// the same set either way — worth knowing before reading two logs and
	// concluding something changed.
	raw := make([]string, 0, len(ks.Keys))
	for k := range ks.Keys {
		raw = append(raw, k)
	}
	sort.Strings(raw)

	if !isInt {
		return iceberg.IsIn(ref, raw...), nil
	}
	vals := make([]int64, 0, len(raw))
	for _, s := range raw {
		v, err := strconv.ParseInt(s, 10, 64)
		if err != nil {
			return nil, fmt.Errorf("key %q on integer column %s: %w", s, col, err)
		}
		vals = append(vals, v)
	}
	return iceberg.IsIn(ref, vals...), nil
}

// composite builds a disjunction of conjunctions: one AND per key, OR'd.
func composite(ks *KeySet, intCols map[string]bool) (iceberg.BooleanExpression, error) {
	// Here the sort does buy determinism: the disjunction is built in this
	// order and rendered in it.
	raw := make([]string, 0, len(ks.Keys))
	for k := range ks.Keys {
		raw = append(raw, k)
	}
	sort.Strings(raw)

	terms := make([]iceberg.BooleanExpression, 0, len(raw))
	for _, joined := range raw {
		parts := strings.Split(joined, keySep)
		if len(parts) != len(ks.KeyCols) {
			return nil, fmt.Errorf("key %q has %d parts, want %d",
				joined, len(parts), len(ks.KeyCols))
		}
		preds := make([]iceberg.BooleanExpression, 0, len(parts))
		for i, col := range ks.KeyCols {
			ref := iceberg.Reference(col)
			if intCols[col] {
				v, err := strconv.ParseInt(parts[i], 10, 64)
				if err != nil {
					return nil, fmt.Errorf("key part %q on integer column %s: %w",
						parts[i], col, err)
				}
				preds = append(preds, iceberg.EqualTo(ref, v))
				continue
			}
			preds = append(preds, iceberg.EqualTo(ref, parts[i]))
		}
		terms = append(terms, conjoin(preds))
	}
	return disjoin(terms), nil
}

func conjoin(preds []iceberg.BooleanExpression) iceberg.BooleanExpression {
	if len(preds) == 1 {
		return preds[0]
	}
	return iceberg.NewAnd(preds[0], preds[1], preds[2:]...)
}

func disjoin(terms []iceberg.BooleanExpression) iceberg.BooleanExpression {
	if len(terms) == 1 {
		return terms[0]
	}
	return iceberg.NewOr(terms[0], terms[1], terms[2:]...)
}
