package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"

	"github.com/XogtaTech/snook-dq"
	"github.com/XogtaTech/snook-load/internal/ice"
)

// tableOpener reads through the table's FileIO, for files that are already
// wherever the table can reach them rather than on this machine.
func tableOpener(ctx context.Context, h *ice.Handle) dq.Opener {
	return dq.BytesOpener(func(p string) ([]byte, error) {
		return h.ReadFile(ctx, p)
	})
}

// checkDQ evaluates the contract's column-scoped rules over the files about to
// be committed, and reports whether the load must stop.
//
// It runs against files this process did not produce — that is the whole point.
// A flow with no extract step (ingest-only, transfer-ingest) receives Parquet
// somebody else wrote, which is the data least entitled to the benefit of the
// doubt, and until now the only data that was never checked.
//
// Reading goes through the table's FileIO rather than the filesystem, because
// by this point the files are wherever the table can reach them, which is
// usually object storage.
func checkDQ(spec string, paths []string, open dq.Opener) error {
	if strings.TrimSpace(spec) == "" || len(paths) == 0 {
		return nil
	}
	var rules []dq.Rule
	if err := json.Unmarshal([]byte(spec), &rules); err != nil {
		return fmt.Errorf("-dq: %w", err)
	}
	results, err := dq.Evaluate(paths, rules, open)
	if err != nil {
		return err
	}
	failed := false
	for _, r := range results {
		fmt.Printf("snook-load: dq %s %s — %s\n", r.Check, r.Verdict, r.Detail)
		if r.Verdict == "fail" {
			failed = true
		}
	}
	if failed {
		// Loudly, and before the commit: a rejected batch must leave the table
		// exactly as it was.
		fmt.Fprintln(os.Stderr, "snook-load: data quality rules failed; nothing was committed")
		return fmt.Errorf("data quality rules failed")
	}
	return nil
}
