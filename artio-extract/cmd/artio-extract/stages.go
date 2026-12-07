package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"

	"github.com/xogtatech/artio-ingest/artio-dq"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-tokstage"
)

// addDQFlag registers -dq: the contract's dq.rules, verbatim JSON, so the rule
// a user authored is the rule that runs.
func addDQFlag(fs *flag.FlagSet) *string {
	return fs.String("dq", "",
		"contract dq.rules as JSON; column-scoped rules are evaluated in the stream")
}

// addPipelineFlags registers -transform-workers and -in-flight and returns
// the function that hands them to the pipeline package; call it after Parse
// and before the run.
//
// They size pipeline.Run: how many batches are transformed at once, and how
// many may be resident between read and write. Zero leaves each to
// ARTIO_TRANSFORM_WORKERS / ARTIO_IN_FLIGHT and then to auto
// (min(GOMAXPROCS, 8) workers, twice that in flight). One worker was the old
// fixed shape, and it left a tokenize stage waiting on a vault holding up
// every other batch.
func addPipelineFlags(fs *flag.FlagSet) func() {
	workers := fs.Int("transform-workers", 0,
		"batches transformed at the same time (0 = auto: min(GOMAXPROCS, 8), or\n\t\t"+
			pipeline.TransformWorkersEnv+"). Overlaps one batch's vault round trip\n\t\t"+
			"with the others'. The unload path ignores it: there each of\n\t\t"+
			"-decode-workers runs its own transform chain")
	inFlight := fs.Int("in-flight", 0,
		"batches resident between read and write at once (0 = auto: twice the\n\t\t"+
			"transform workers, or "+pipeline.InFlightEnv+"); the memory budget of the\n\t\t"+
			"overlapped pipeline. Ignored by the unload path, as -transform-workers is")
	return func() {
		pipeline.SetDefaultOptions(pipeline.Options{
			TransformWorkers: max(*workers, 0), InFlight: max(*inFlight, 0),
		})
	}
}

// transformWorkers is the number of transform workers the overlapped
// pipeline will run after the flags have been applied: what the sql, files
// and kafka paths size their vault budgets against, as the unload sizes its
// against -decode-workers. Eight workers sharing a vault client told to keep
// two requests in flight would spend most of their time waiting on it.
func transformWorkers() int {
	return pipeline.DefaultOptions().Resolved().TransformWorkers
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

// asTransform turns the stage list into the single hook artio-decode takes.
//
// The unload path cannot use pipeline.Run: artio-decode owns the read loop and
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

	// Derived rather than switched. The previous version enumerated mode
	// combinations and returned on the default arm, so a mode added later
	// recorded nothing at all — which is how an encrypt-only run produced a
	// manifest with no tokenization block and no sign anything was missing.
	var parts []string
	if len(st.FPEColumns) > 0 {
		parts = append(parts, "fpe")
	}
	if len(st.VaultColumns) > 0 {
		parts = append(parts, "vault-token")
	}
	if len(st.EncryptColumns) > 0 {
		parts = append(parts, "encrypt")
	}
	if len(st.PseudonymizeColumns) > 0 {
		parts = append(parts, "pseudonymize")
	}
	if len(st.MaskColumns) > 0 {
		parts = append(parts, "mask")
	}
	if len(parts) == 0 {
		return
	}
	mode := strings.Join(parts, "+")
	if mode == "" {
		mode = "none"
	}

	m.Tokenization = tokenStats(mode, st)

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
		fmt.Printf("artio-extract: dq %s %s — %s\n", r.Check, r.Verdict, r.Detail)
		if r.Verdict == "fail" {
			failed = true
		}
	}
	if failed {
		fmt.Fprintln(os.Stderr,
			"artio-extract: data quality rules failed; nothing was handed on")
	}
	return failed
}

// tokenStats maps what the stage counted into what the manifest records.
//
// Its own function because the mapping is where the evidence is lost. Twice
// now a counter has been added to the stage and to the manifest and not to the
// line between them, and the result is not an error — it is a manifest that
// reports zero for work that happened. A pure function can be tested field by
// field; a block inlined in a writer cannot.
func tokenStats(mode string, st tokstage.Stats) *manifest.TokenStats {
	out := &manifest.TokenStats{
		Mode: mode,
		Columns: append(append(append([]string{}, st.FPEColumns...),
			st.PseudonymizeColumns...), st.MaskColumns...),
		VaultColumns:        st.VaultColumns,
		EncryptColumns:      st.EncryptColumns,
		PseudonymizeColumns: st.PseudonymizeColumns,
		MaskColumns:         st.MaskColumns,
		ValuesTokenized:     st.ValuesTokens,
		ValuesEmpty:         st.ValuesEmpty,
		ValuesSent:          st.ValuesSent,
		ValuesEncrypted:     st.ValuesEncrypted,
	}

	// Recorded only when the vault said so, so that a zero in the manifest is
	// the vault reporting nothing new rather than nobody having been asked.
	if st.VaultReported {
		minted, lookedUp := st.VaultMinted, st.VaultLookedUp
		out.ValuesMinted = &minted
		out.ValuesLookedUp = &lookedUp
	}
	return out
}
