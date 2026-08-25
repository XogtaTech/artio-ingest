package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/XogtaTech/snook-dq"
	"github.com/XogtaTech/snook-extract/internal/manifest"
	"github.com/XogtaTech/snook-extract/internal/pipeline"
	"github.com/XogtaTech/snook-tokstage"
)

// addDQFlag registers -dq: the contract's dq.rules, verbatim JSON, so the rule
// a user authored is the rule that runs.
func addDQFlag(fs *flag.FlagSet) *string {
	return fs.String("dq", "",
		"contract dq.rules as JSON; column-scoped rules are evaluated in the stream")
}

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

// asTransform turns the stage list into the single hook snook-decode takes.
//
// The unload path cannot use pipeline.Run: snook-decode owns the read loop and
// the writer, and decoding EBCDIC to a temp file so it could be re-read through
// the stages would put cleartext on disk — the one thing §4.1 forbids. So the
// stages run inside its flush instead, on the batch, before it is written.
//
// The structural checks run once, against the first batch's schema, because
// that is the earliest this side ever sees it.
func asTransform(stages []pipeline.Transform) func(arrow.Record) (arrow.Record, error) {
	if len(stages) == 0 {
		return nil
	}
	checked := false
	return func(rec arrow.Record) (arrow.Record, error) {
		if !checked {
			for _, s := range stages {
				c, ok := s.(pipeline.Checker)
				if !ok {
					continue
				}
				if err := c.Check(rec.Schema()); err != nil {
					return nil, fmt.Errorf("%s: %w", s.Name(), err)
				}
			}
			checked = true
		}
		var err error
		for _, s := range stages {
			rec, err = s.Apply(rec)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", s.Name(), err)
			}
		}
		return rec, nil
	}
}

// recordShards puts the written files into the manifest.
//
// They were measured and digested on the way past, so nothing is read back —
// which for a remote shard would mean downloading what was just uploaded. One
// shard is the ordinary case and produces the manifest it always did: a single
// output, no parts list.
func recordShards(m *manifest.Manifest, shards []pipeline.Shard, out, query string) (int64, string) {
	if len(shards) == 0 {
		return 0, ""
	}
	parts := make([]manifest.Part, 0, len(shards))
	var total int64
	for _, sh := range shards {
		parts = append(parts, manifest.Part{
			Path: sh.Name, Bytes: sh.Bytes, SHA256: sh.SHA256,
			Rows: int(sh.Rows), Query: query,
		})
		total += sh.Bytes
	}
	if len(parts) == 1 {
		m.Output.Path = parts[0].Path
		return total, parts[0].SHA256
	}
	m.Output.Path = out
	m.Output.Parts = parts
	return total, manifest.CombinedDigest(parts)
}

// recordTokenization writes what the stage actually did.
//
// It was four copies of the same block, each hardcoding "fpe" — which reported
// a vault-tokenized card column as format-preserving-encrypted, a claim that is
// not merely imprecise but false: FPE is reversible with the key and a vault
// token is not.
func recordTokenization(m *manifest.Manifest, s *tokstage.Stage) {
	if s == nil {
		return
	}
	st := s.Stats()
	mode := ""
	switch {
	case len(st.FPEColumns) > 0 && len(st.VaultColumns) > 0:
		mode = "fpe+vault-token"
	case len(st.VaultColumns) > 0:
		mode = "vault-token"
	case len(st.FPEColumns) > 0:
		mode = "fpe"
	case len(st.PseudonymizeColumns) > 0 && len(st.MaskColumns) > 0:
		mode = "pseudonymize+mask"
	case len(st.PseudonymizeColumns) > 0:
		mode = "pseudonymize"
	case len(st.MaskColumns) > 0:
		mode = "mask"
	default:
		return
	}
	if mode == "" {
		return
	}
	m.Tokenization = &manifest.TokenStats{
		Mode: mode,
		Columns: append(append(append([]string{}, st.FPEColumns...),
			st.PseudonymizeColumns...), st.MaskColumns...),
		VaultColumns:    st.VaultColumns,
		ValuesTokenized: st.ValuesTokens, ValuesEmpty: st.ValuesEmpty,
		ValuesSent: st.ValuesSent,
	}
	// The per-mode column lists are evidence too — "how was this field
	// protected" is answered per column, not by one mode string.
	m.Tokenization.PseudonymizeColumns = st.PseudonymizeColumns
	m.Tokenization.MaskColumns = st.MaskColumns
	// Recorded only when the vault said so, so that a zero in the manifest is
	// the vault reporting nothing new rather than nobody having been asked.
	if st.VaultReported {
		minted, lookedUp := st.VaultMinted, st.VaultLookedUp
		m.Tokenization.ValuesMinted = &minted
		m.Tokenization.ValuesLookedUp = &lookedUp
	}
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
