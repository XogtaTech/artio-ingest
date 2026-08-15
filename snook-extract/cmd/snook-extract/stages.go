package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/XogtaTech/snook-dq"
	"github.com/XogtaTech/snook-extract/internal/manifest"
	"github.com/XogtaTech/snook-extract/internal/pipeline"
	"github.com/XogtaTech/snook-tokstage"
)

// buildValidate makes the validate stage from the contract's rules, or nil
// when none are column-scoped.
func buildValidate(spec string) (*pipeline.Validate, error) {
	if strings.TrimSpace(spec) == "" {
		return nil, nil
	}
	var rules []dq.Rule
	if err := json.Unmarshal([]byte(spec), &rules); err != nil {
		return nil, fmt.Errorf("-dq: %w", err)
	}
	return pipeline.NewValidate(rules)
}

// assembleStages puts them in the one order that works.
//
// validate first: the rules describe what the source is meant to contain, so
// running them after tokenize would check ciphertext. Both are typed pointers
// that may be nil, and a nil pointer in a non-nil interface is not nil — hence
// the explicit tests rather than appending whatever was passed.
func assembleStages(v *pipeline.Validate, t *tokstage.Stage) []pipeline.Transform {
	var stages []pipeline.Transform
	if v != nil {
		stages = append(stages, v)
	}
	if tk := pipeline.NewTokenize(tokenizerFor(t)); tk != nil {
		stages = append(stages, tk)
	}
	return stages
}

// recordDQ folds the validate stage's verdicts into the manifest and reports
// whether the run should fail.
//
// The verdicts come from the stream rather than from a second pass over the
// written file: one evaluation, on the values the rules were written about.
func recordDQ(m *manifest.Manifest, v *pipeline.Validate) bool {
	if v == nil {
		return false
	}
	failed := false
	for _, r := range v.Results() {
		m.DQ = append(m.DQ, manifest.DQResult{
			Check: r.Check, Columns: r.Columns, Verdict: r.Verdict, Detail: r.Detail,
		})
		fmt.Printf("snook-extract: dq %s %s — %s\n", r.Check, r.Verdict, r.Detail)
		if r.Verdict == "fail" {
			failed = true
		}
	}
	if failed {
		fmt.Fprintln(os.Stderr,
			"snook-extract: data quality rules failed; nothing was handed on")
	}
	return failed
}
