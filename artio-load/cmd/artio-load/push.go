package main

import (
	"context"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
)

// The push is the product. A regulated site cannot hand its database
// credentials to a service running in someone else's cloud, and standing up a
// cluster next to the warehouse is the thing they were trying to avoid. So the
// extract runs on the source system, and the bytes leave outbound, on this
// side's initiative, through the same FileIO and the same catalog credentials
// the table is already reached with. Nothing is opened inbound, and no second
// set of cloud credentials lives in a second binary.

// readableLocally returns the subset of paths that exist on this machine.
//
// A path that is not here has already been landed by something else — an
// ingest-only flow pointing at a file in object storage — and there is nothing
// to push.
func readableLocally(paths []string) []string {
	var out []string
	for _, p := range paths {
		if _, err := os.Stat(stripFileScheme(p)); err == nil {
			out = append(out, p)
		}
	}
	return out
}

func stripFileScheme(p string) string {
	return strings.TrimPrefix(p, "file://")
}

// samePlace reports whether a source and its destination are the same file,
// which is what happens when the platform does run beside the warehouse and the
// extract wrote straight to the landed prefix. Copying a file onto itself
// truncates it, so this is a correctness check, not an optimisation.
//
// The object-store case matters now that -object-prefix @table resolves the
// destination from the catalog: a file that already sits inside the table's
// own location is referenced where it is, and copying it onto itself through
// the FileIO would at best rewrite it and at worst empty it.
func samePlace(src, dst string) bool {
	if !strings.Contains(dst, "://") || strings.HasPrefix(dst, "file://") {
		a, err1 := filepath.Abs(stripFileScheme(src))
		b, err2 := filepath.Abs(stripFileScheme(dst))
		return err1 == nil && err2 == nil && a == b
	}
	// Two URIs are the same object when they are the same URI. Nothing
	// cleverer: a store's aliases (a path-style and a virtual-host form of one
	// bucket) are not something this can decide, and guessing they differ
	// costs a copy while guessing they match loses the file.
	return src == dst
}

// joinPrefix places name inside prefix, keeping prefix's query string where it
// belongs.
//
// Concatenating the two is what this used to do, and it is wrong for any
// object-store URL that carries configuration: the endpoint, region and
// addressing style live in the query string, so
//
//	s3://bucket/landed?endpoint=http://host:9000  +  /part.parquet
//
// produces the key "landed?endpoint=http://host:9000/part.parquet" — the whole
// query pushed inside the object name. The store then rejects it as an invalid
// argument, or worse, accepts an object nobody will find again. artio-extract
// hit this and fixed it; the same mistake was still here.
func joinPrefix(prefix, name string) string {
	if !strings.Contains(prefix, "://") || strings.HasPrefix(prefix, "file://") {
		return strings.TrimRight(prefix, "/") + "/" + name
	}
	u, err := url.Parse(prefix)
	if err != nil {
		// Unparseable: fall back to the old behaviour rather than dropping the
		// push, and let the store report what it makes of it.
		return strings.TrimRight(prefix, "/") + "/" + name
	}
	u.Path = strings.TrimRight(u.Path, "/") + "/" + name
	return u.String()
}

// pushFiles copies a batch's files to the landed prefix through the table's
// FileIO and returns how many moved. Files already in place are left alone.
//
// A source is read from wherever it actually is. Usually that is this machine,
// because this usually runs beside the extract — but not always: a further
// catalog is told about a copy that was landed on another cloud, and with
// -object-prefix @table the destination is the table's own location on a
// third. So the read goes through the FileIO for the source's scheme,
// configured by the catalog properties, and the write through the table's own.
// The alternative — refusing anything not on local disk — is what stopped a
// Unity managed table being a destination at all, since it cannot be told
// about files where they already are.
//
// The copy is streamed. Reading each file into memory first cost as much RAM as
// the largest data file, which on an unsharded extract is the entire extract —
// and the source system this runs on is somebody's database host, not a machine
// sized for holding a copy of their table.
func pushFiles(ctx context.Context, h *ice.Handle, props map[string]string, prefix string, srcs []string) (int, error) {
	pushed := 0
	for _, src := range srcs {
		dst := joinPrefix(prefix, filepath.Base(src))
		if samePlace(src, dst) {
			continue
		}
		moved, err := pushOne(ctx, h, props, src, dst)
		if err != nil {
			return pushed, err
		}
		if moved {
			pushed++
		}
	}
	return pushed, nil
}

// pushOne copies a single file, and reports whether it moved.
//
// Its own function so that the opened source and the rewritten copy of it are
// closed when this file is done rather than when the batch is.
func pushOne(ctx context.Context, h *ice.Handle, props map[string]string, src, dst string) (bool, error) {
	f, size, err := ice.OpenSource(ctx, props, src)
	if err != nil {
		return false, fmt.Errorf("push %s: %w", filepath.Base(src), err)
	}
	defer f.Close()
	// Already there, the same size: the extract mirrored it in the same pass
	// as the primary, and this load is a further catalog being told about that
	// copy. Uploading it again would cost the transfer and change nothing; a
	// different size is a different file, and is replaced. A store that will
	// not say how big the source is (size < 0) is not evidence of a match, so
	// the copy goes ahead.
	//
	// Not asked at all of a table whose files must be stamped with its field
	// ids: what would land is not the file that is here, so the two sizes have
	// nothing to say to each other.
	if size >= 0 && !h.FileFieldIDsRequired() {
		if have, ok := h.ObjectSize(ctx, dst); ok && have == size {
			fmt.Fprintf(os.Stderr, "artio-load: %s already at %s, not pushed again\n", filepath.Base(src), dst)
			return false, nil
		}
	}
	// What is uploaded is usually the file itself. It is a rewrite of it when
	// the destination table can only name a file's columns by the Iceberg
	// field ids in it and this file has none — Unity, today — and the rewrite
	// streams alongside the upload rather than landing anywhere first.
	body, stamped, err := h.SourceForPush(ctx, filepath.Base(src), f)
	if err != nil {
		return false, fmt.Errorf("push %s: %w", filepath.Base(src), err)
	}
	defer body.Close()
	if stamped {
		fmt.Fprintf(os.Stderr, "artio-load: %s pushed with the table's field ids stamped into it\n",
			filepath.Base(src))
	}
	if _, err := h.WriteFrom(ctx, dst, body); err != nil {
		return false, fmt.Errorf("push %s to %s: %w", filepath.Base(src), dst, err)
	}
	return true, nil
}
