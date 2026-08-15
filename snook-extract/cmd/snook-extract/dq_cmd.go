package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/XogtaTech/snook-extract/internal/dq"
	"github.com/XogtaTech/snook-extract/internal/manifest"
)

// addDQFlag registers -dq on a subcommand. The value is the contract's
// dq.rules array, verbatim JSON, so the rule a user authored is the rule that
// runs — no translation step to disagree about.
func addDQFlag(fs *flag.FlagSet) *string {
	return fs.String("dq", "",
		"contract dq.rules as JSON; column-scoped rules are evaluated over the output")
}

// applyDQ evaluates the column-scoped rules over what was just written, records
// the verdicts on the manifest as evidence, and reports whether the run should
// fail. Call it before Finalize so the verdicts are inside the hashed manifest
// rather than alongside it.
//
// Row-count rules are not evaluated here: snook-run answers those from the
// manifest, which is the only place that can see the previous run.
func applyDQ(spec string, m *manifest.Manifest, outPath string) (bool, error) {
	if strings.TrimSpace(spec) == "" {
		return false, nil
	}
	var rules []dq.Rule
	if err := json.Unmarshal([]byte(spec), &rules); err != nil {
		return false, fmt.Errorf("-dq: %w", err)
	}
	paths := dataPaths(m, outPath)
	if len(paths) == 0 {
		return false, nil
	}
	results, err := dq.Evaluate(paths, rules)
	if err != nil {
		return false, err
	}
	failed := false
	for _, r := range results {
		m.DQ = append(m.DQ, manifest.DQResult{
			Check: r.Check, Columns: r.Columns, Verdict: r.Verdict, Detail: r.Detail,
		})
		fmt.Printf("snook-extract: dq %s %s — %s\n", r.Check, r.Verdict, r.Detail)
		if r.Verdict == "fail" {
			failed = true
		}
	}
	return failed, nil
}

// dataPaths resolves the files the manifest describes: the parallel extract's
// parts when there are any, otherwise the single output.
func dataPaths(m *manifest.Manifest, outPath string) []string {
	var out []string
	if len(m.Output.Parts) > 0 {
		for _, p := range m.Output.Parts {
			path := p.Path
			if _, err := os.Stat(path); err != nil {
				path = filepath.Join(outPath, filepath.Base(p.Path))
			}
			out = append(out, path)
		}
		return out
	}
	if m.Output.Path != "" {
		return []string{m.Output.Path}
	}
	if outPath != "" {
		return []string{outPath}
	}
	return nil
}
