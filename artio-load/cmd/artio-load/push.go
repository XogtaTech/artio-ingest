package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-load/internal/inmanifest"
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
	path, query := splitQuery(prefix)
	return strings.TrimRight(path, "/") + "/" + name + query
}

// splitQuery takes an object-store URL apart at its first "?", and leaves
// both parts as they were written: a path that is parsed and written again
// has a %20 for each blank, which is another object. A local path has no
// query, whatever is in it.
func splitQuery(prefix string) (path, query string) {
	if !strings.Contains(prefix, "://") || strings.HasPrefix(prefix, "file://") {
		return prefix, ""
	}
	if i := strings.IndexByte(prefix, '?'); i >= 0 {
		return prefix[:i], prefix[i:]
	}
	return prefix, ""
}

// storedPrefix is where a batch's files lie as a table names them: the landed
// prefix without the query that configures a store. The table's FileIO has
// its settings from the catalog's properties, and takes a query for a part of
// the object's name.
func storedPrefix(prefix string) string {
	path, _ := splitQuery(strings.TrimSpace(prefix))
	return strings.TrimRight(path, "/")
}

// landing is where one file of a batch is referenced by the table, and
// whether it has to be copied there first.
type landing struct {
	src  string // where the extract left it
	path string // where the table reads it
	dst  string // the same place, as the FileIO is asked for it
	push bool
}

// landBatch decides where each of a batch's files lands under prefix.
//
// A file lands under its own name unless that name is taken by different
// bytes. The name alone never was evidence of anything: a file called
// extract.parquet from today and one from yesterday are two batches. This
// used to skip the push when an object of the same name and size was already
// there, and replace it when the size differed. Two batches whose files
// shared a name and a size therefore committed the first batch's data twice
// and the second's never; with different sizes, the second overwrote a file
// the first batch's snapshot still referenced. Both silently.
//
// So an object already at the name is reused only when its content is the
// manifest's: the same SHA-256 the extract recorded for the file. That is the
// case the skip existed for — the extract mirrored the file there in the same
// pass, or an earlier attempt at this batch pushed it before failing — and
// there the copy is still saved. Anything else at the name is somebody else's
// file and is left alone; this one lands beside it under a name its content
// makes unique (<stem>-<digest>.parquet, or the batch's input manifest digest
// when the extract recorded none), which a retry of the same batch finds again.
//
// What is landed for a table whose files must be stamped with its field ids
// (FileFieldIDsRequired, which is every table) is not the file the manifest
// describes, so its digest says nothing about an object there: such a file is
// pushed every time, under its own name when that is free and the unique one
// otherwise, and a file the extract wrote straight into the table's location
// gets a stamped copy beside it.
func landBatch(ctx context.Context, h *ice.Handle, prefix, batchDigest string, parts []inmanifest.Part) []landing {
	comparable := !h.FileFieldIDsRequired()
	var out []landing
	for _, p := range parts {
		name := filepath.Base(p.Path)
		l := landing{src: p.Path, path: prefix + "/" + name, dst: joinPrefix(prefix, name)}
		if samePlace(l.src, l.dst) {
			if comparable {
				out = append(out, l)
				continue
			}
			// The file is already where the table keeps its data, as the
			// extract wrote it. A stamped copy lands beside it; the original
			// is not rewritten in place.
			name = uniqueName(name, p, batchDigest)
			l.path, l.dst, l.push = prefix+"/"+name, joinPrefix(prefix, name), true
			out = append(out, l)
			continue
		}
		switch h.Holds(ctx, l.dst, p, comparable) {
		case ice.HoldsNothing:
			l.push = true
		case ice.HoldsThis:
		case ice.HoldsOther:
			name = uniqueName(name, p, batchDigest)
			l.path, l.dst = prefix+"/"+name, joinPrefix(prefix, name)
			l.push = h.Holds(ctx, l.dst, p, comparable) != ice.HoldsThis
		}
		out = append(out, l)
	}
	return out
}

// uniqueName is name with its content's digest in it, or, when the extract
// recorded none, the digest of the batch's input manifest and the file's path:
// the same for every attempt at one batch, and different from every other.
func uniqueName(name string, p inmanifest.Part, batchDigest string) string {
	tag := strings.TrimPrefix(p.SHA256, "sha256:")
	if tag == "" {
		sum := sha256.Sum256([]byte(batchDigest + "\x00" + p.Path))
		tag = hex.EncodeToString(sum[:])
	}
	if len(tag) > 16 {
		tag = tag[:16]
	}
	ext := filepath.Ext(name)
	return strings.TrimSuffix(name, ext) + "-" + tag + ext
}

// pushFiles copies the batch's files that landBatch said must move, through
// the table's FileIO, and returns how many moved.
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
func pushFiles(ctx context.Context, h *ice.Handle, props map[string]string, landings []landing) (int, error) {
	pushed := 0
	for _, l := range landings {
		if !l.push {
			if !samePlace(l.src, l.dst) {
				fmt.Fprintf(os.Stderr, "artio-load: %s already at %s with the same content, not pushed again\n",
					filepath.Base(l.src), l.dst)
			}
			continue
		}
		if err := pushOne(ctx, h, props, l.src, l.dst); err != nil {
			return pushed, err
		}
		pushed++
	}
	return pushed, nil
}

// pushOne copies a single file.
//
// Its own function so that the opened source and the rewritten copy of it are
// closed when this file is done rather than when the batch is.
func pushOne(ctx context.Context, h *ice.Handle, props map[string]string, src, dst string) error {
	f, _, err := ice.OpenSource(ctx, props, src)
	if err != nil {
		return fmt.Errorf("push %s: %w", filepath.Base(src), err)
	}
	defer f.Close()
	// What is uploaded is the file rewritten with the table's Iceberg field
	// ids when it carries none (the extract's never do), and the file itself
	// when it does. The rewrite streams alongside the upload rather than
	// landing anywhere first.
	body, stamped, err := h.SourceForPush(ctx, filepath.Base(src), f)
	if err != nil {
		return fmt.Errorf("push %s: %w", filepath.Base(src), err)
	}
	defer body.Close()
	if stamped {
		fmt.Fprintf(os.Stderr, "artio-load: %s pushed with the table's field ids stamped into it\n",
			filepath.Base(src))
	}
	if _, err := h.WriteFrom(ctx, dst, body); err != nil {
		return fmt.Errorf("push %s to %s: %w", filepath.Base(src), dst, err)
	}
	return nil
}
