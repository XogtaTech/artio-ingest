package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// runResync pushes shards a previous run had to hold locally.
//
// The separation is deliberate. An extract reads a source that may be a
// database whose rows will not be there tomorrow, so it must finish reading
// whatever happens to the destination. Delivering those bytes is a different
// job with a different failure mode — it is safely repeatable, needs no source
// system, and typically runs after somebody has fixed a credential or a bucket
// policy. Retrying it should not mean re-reading a mainframe.
//
// It works from the manifest rather than from a directory listing, because the
// manifest is what records where each held shard was going. A directory of
// Parquet files does not know its own destination.
func runResync(args []string) int {
	fs := flag.NewFlagSet("resync", flag.ExitOnError)
	manifestPath := fs.String("manifest", "",
		"manifest of the run that spilled; its pending_sync list is the work")
	dryRun := fs.Bool("dry-run", false,
		"list what would be pushed, and where, without pushing it")
	keep := fs.Bool("keep-local", false,
		"leave the local copies in place after a successful push")
	_ = fs.Parse(args)

	if *manifestPath == "" {
		fmt.Fprintln(os.Stderr, "resync requires -manifest")
		return 2
	}
	raw, err := os.ReadFile(*manifestPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "read manifest: %v\n", err)
		return 1
	}
	var m manifest.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		fmt.Fprintf(os.Stderr, "parse manifest: %v\n", err)
		return 1
	}
	if len(m.Output.PendingSync) == 0 {
		fmt.Println("resync: nothing pending; this run's output is all at the destination")
		return 0
	}

	var remaining []manifest.Pending
	pushed, failed := 0, 0
	for _, p := range m.Output.PendingSync {
		if *dryRun {
			fmt.Printf("would push %s -> %s (%d bytes)\n", p.Local, p.Name, p.Bytes)
			remaining = append(remaining, p)
			continue
		}
		if err := pushOne(p); err != nil {
			// Kept, not dropped: a destination that is still broken is the
			// reason this file exists, and losing it on a failed retry would
			// defeat the entire mechanism.
			fmt.Fprintf(os.Stderr, "resync %s: %v\n", p.Name, err)
			p.Reason = err.Error()
			remaining = append(remaining, p)
			failed++
			continue
		}
		fmt.Printf("resync: %s -> %s (%d bytes)\n", p.Local, p.Name, p.Bytes)
		pushed++
		if !*keep {
			if err := os.Remove(p.Local); err != nil && !os.IsNotExist(err) {
				fmt.Fprintf(os.Stderr, "resync: pushed but could not remove %s: %v\n",
					p.Local, err)
			}
		}
	}

	if *dryRun {
		return 0
	}
	// The manifest is rewritten so it keeps telling the truth about where this
	// run's data is. A shard that arrived must stop being listed as pending, or
	// the next resync pushes it again.
	m.Output.PendingSync = remaining
	if err := rewriteManifest(*manifestPath, raw, remaining); err != nil {
		fmt.Fprintf(os.Stderr, "resync: pushed %d but could not update the manifest: %v\n",
			pushed, err)
		return 1
	}
	fmt.Printf("resync: %d pushed, %d still held\n", pushed, len(remaining))
	if failed > 0 {
		return 1
	}
	return 0
}

// pushOne uploads a single held shard to the destination it was meant for.
func pushOne(p manifest.Pending) error {
	f, err := os.Open(p.Local)
	if err != nil {
		return err
	}
	defer f.Close()

	sink, _, err := pipeline.SinkForOutput(p.Name)
	if err != nil {
		return err
	}
	// Shard zero of a one-shard sink: the name in the manifest is the full
	// destination of this specific object, so no shard numbering is re-applied.
	w, _, err := sink.Create(0)
	if err != nil {
		return err
	}
	if _, err := io.Copy(w, f); err != nil {
		_ = w.Close()
		return err
	}
	// For an object store this close is the upload completing, so it is the
	// call that decides whether the push worked.
	return w.Close()
}

// rewriteManifest updates only the pending list, leaving every other field
// exactly as it was written.
//
// Re-marshalling the parsed struct would be simpler and wrong: a manifest is
// hash-chained and read by other tools, and a round trip through this binary's
// current struct would silently drop any field it does not know about and
// reorder the rest.
func rewriteManifest(path string, raw []byte, remaining []manifest.Pending) error {
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return err
	}
	var out map[string]json.RawMessage
	if err := json.Unmarshal(doc["output"], &out); err != nil {
		return err
	}
	if len(remaining) == 0 {
		delete(out, "pending_sync")
	} else {
		b, err := json.Marshal(remaining)
		if err != nil {
			return err
		}
		out["pending_sync"] = b
	}
	ob, err := json.Marshal(out)
	if err != nil {
		return err
	}
	doc["output"] = ob
	final, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(final, '\n'), 0o640) // #nosec G306 -- 0640: group-readable by design so the delivery/operator group can read run evidence; contains no secret
}
