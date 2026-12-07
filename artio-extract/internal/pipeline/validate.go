package pipeline

import (
	"github.com/apache/arrow-go/v18/arrow"

	"github.com/xogtatech/artio-ingest/artio-dq"
)

// Validate is the validate stage: the contract's column-scoped rules, applied
// to batches as they pass.
//
// It runs before tokenize, which is the only order that works. A rule like
// accepted_values or matches_pattern describes what the source is supposed to
// contain; run it after protection and it would be describing ciphertext, and
// would fail for reasons that have nothing to do with the data.
//
// It also runs before write, so a batch that breaks its rules never reaches a
// file — which matters more here than in most products, because the file is
// about to be pushed off the premises.
type Validate struct {
	ev *dq.BatchEvaluator
}

// NewValidate returns nil when the contract declares no column-scoped rules.
func NewValidate(rules []dq.Rule) (*Validate, error) {
	ev, err := dq.NewBatchEvaluator(rules)
	if err != nil || ev == nil {
		return nil, err
	}
	return &Validate{ev: ev}, nil
}

func (v *Validate) Name() string { return "validate" }

// Apply inspects and hands the batch on unchanged.
func (v *Validate) Apply(rec arrow.Record) (arrow.Record, error) {
	if v == nil {
		return rec, nil
	}
	if err := v.ev.Batch(rec); err != nil {
		return nil, err
	}
	return rec, nil
}

// Results are the verdicts, once every batch has been through.
func (v *Validate) Results() []dq.Result {
	if v == nil {
		return nil
	}
	return v.ev.Results()
}
