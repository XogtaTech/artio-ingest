package dq

import (
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
)

// BatchEvaluator applies the column-scoped rules to record batches as they go
// past, rather than to a file after it is written.
//
// It exists because the extract now validates in the stream: the checks have to
// see the source values, which means running before tokenization, which means
// running before there is a file. Evaluate — the file path — remains for
// snook-load, which is handed files somebody else produced and has nothing to
// stream.
//
// Both share the evaluators below them, so "accepted_values" cannot come to
// mean one thing on the way out and another on the way in. That divergence is
// the reason this package is shared rather than copied.
// Safe for concurrent use: a parallel extract runs one reader per partition
// through one set of stages, so the running state is shared. The lock is held
// across the fold because the evaluators accumulate — unlike the ciphers in
// tokstage, there is no read-only fast path to keep outside it.
type BatchEvaluator struct {
	mu    sync.Mutex
	evals []*evaluator
	rows  int64
}

// NewBatchEvaluator returns nil when no column-scoped rule is declared, so a
// caller can append the stage unconditionally.
func NewBatchEvaluator(rules []Rule) (*BatchEvaluator, error) {
	var evals []*evaluator
	for _, r := range rules {
		if !ColumnChecks[r.Check] {
			continue
		}
		evals = append(evals, newEvaluator(r))
	}
	if len(evals) == 0 {
		return nil, nil
	}
	return &BatchEvaluator{evals: evals}, nil
}

// Batch folds one record batch into every rule's running state.
func (b *BatchEvaluator) Batch(rec arrow.Record) error {
	if b == nil {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.rows += rec.NumRows()
	for _, e := range b.evals {
		e.batch(rec)
	}
	return nil
}

// Results are the verdicts over everything seen so far.
func (b *BatchEvaluator) Results() []Result {
	if b == nil {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]Result, 0, len(b.evals))
	for _, e := range b.evals {
		out = append(out, e.result(b.rows))
	}
	return out
}
