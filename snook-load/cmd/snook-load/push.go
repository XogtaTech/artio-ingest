package main

import (
	"context"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	"github.com/XogtaTech/snook-load/internal/ice"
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
func samePlace(src, dst string) bool {
	if !strings.Contains(dst, "://") || strings.HasPrefix(dst, "file://") {
		a, err1 := filepath.Abs(stripFileScheme(src))
		b, err2 := filepath.Abs(stripFileScheme(dst))
		return err1 == nil && err2 == nil && a == b
	}
	return false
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
// argument, or worse, accepts an object nobody will find again. snook-extract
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

// pushFiles copies local files to the landed prefix through the table's FileIO
// and returns how many moved. Files already in place are left alone.
//
// The copy is streamed. Reading each file into memory first cost as much RAM as
// the largest data file, which on an unsharded extract is the entire extract —
// and the source system this runs on is somebody's database host, not a machine
// sized for holding a copy of their table.
func pushFiles(ctx context.Context, h *ice.Handle, prefix string, srcs []string) (int, error) {
	pushed := 0
	for _, src := range srcs {
		dst := joinPrefix(prefix, filepath.Base(src))
		if samePlace(src, dst) {
			continue
		}
		f, err := os.Open(stripFileScheme(src))
		if err != nil {
			return pushed, fmt.Errorf("push %s: %w", filepath.Base(src), err)
		}
		// Already there, the same size: the extract mirrored it in the same
		// pass as the primary, and this load is a further catalog being told
		// about that copy. Uploading it again would cost the transfer and
		// change nothing; a different size is a different file, and is
		// replaced.
		if st, err := f.Stat(); err == nil {
			if have, ok := h.ObjectSize(ctx, dst); ok && have == st.Size() {
				_ = f.Close()
				fmt.Fprintf(os.Stderr, "snook-load: %s already at %s, not pushed again\n", filepath.Base(src), dst)
				continue
			}
		}
		_, err = h.WriteFrom(ctx, dst, f)
		_ = f.Close()
		if err != nil {
			return pushed, fmt.Errorf("push %s to %s: %w", filepath.Base(src), dst, err)
		}
		pushed++
	}
	return pushed, nil
}
