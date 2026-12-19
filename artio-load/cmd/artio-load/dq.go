package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-dq"
	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"

	"github.com/apache/arrow-go/v18/parquet"
)

// tableOpener reads through the table's FileIO, for files that are already
// wherever the table can reach them rather than on this machine.
func tableOpener(ctx context.Context, h *ice.Handle) dq.Opener {
	return dq.BytesOpener(func(p string) ([]byte, error) {
		return h.ReadFile(ctx, p)
	})
}

// mixedOpener reads each file from wherever it actually is: locally when this
// machine still holds it, through the table's FileIO when it does not.
//
// Choosing one opener for the whole batch broke exactly the mixed case a
// partial-push retry produces: some shards held back locally, earlier ones
// already landed at the destination. Reading the held shards "through the
// table" found nothing, and a load that a push-first ordering would have
// completed died on its own quality check.
func mixedOpener(ctx context.Context, h *ice.Handle, localPaths []string) dq.Opener {
	local := make(map[string]bool, len(localPaths))
	for _, p := range localPaths {
		local[p] = true
	}
	remote := tableOpener(ctx, h)
	return func(path string) (parquet.ReaderAtSeeker, io.Closer, error) {
		if local[path] {
			return dq.LocalOpener(path)
		}
		return remote(path)
	}
}

// sourceOpener reads each file where the batch holds it rather than where the
// table will: locally when this machine has it, otherwise through the FileIO
// for its own scheme, configured by the catalog properties.
//
// The table's FileIO cannot answer for it. With -object-prefix @table the
// destination is the table's location — on another store, and possibly another
// cloud, from the one the batch was landed on — and the files are not there
// yet at all, because the check deliberately runs before the copy.
func sourceOpener(ctx context.Context, props map[string]string, localPaths []string) dq.Opener {
	local := make(map[string]bool, len(localPaths))
	for _, p := range localPaths {
		local[p] = true
	}
	elsewhere := dq.BytesOpener(func(p string) ([]byte, error) {
		f, _, err := ice.OpenSource(ctx, props, p)
		if err != nil {
			return nil, err
		}
		defer f.Close()
		return io.ReadAll(f)
	})
	return func(path string) (parquet.ReaderAtSeeker, io.Closer, error) {
		if local[path] {
			return dq.LocalOpener(path)
		}
		return elsewhere(path)
	}
}

// eitherOpener reads the paths in first with one opener and every other path
// with the other.
func eitherOpener(first map[string]bool, a, b dq.Opener) dq.Opener {
	return func(path string) (parquet.ReaderAtSeeker, io.Closer, error) {
		if first[path] {
			return a(path)
		}
		return b(path)
	}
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
		fmt.Printf("artio-load: dq %s %s — %s\n", r.Check, r.Verdict, r.Detail)
		if r.Verdict == "fail" {
			failed = true
		}
	}
	if failed {
		// Loudly, and before the commit: a rejected batch must leave the table
		// exactly as it was.
		fmt.Fprintln(os.Stderr, "artio-load: data quality rules failed; nothing was committed")
		return fmt.Errorf("data quality rules failed")
	}
	return nil
}
