package main

import (
	"context"
	"fmt"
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

// pushFiles copies local files to the landed prefix through the table's FileIO
// and returns how many moved. Files already in place are left alone.
func pushFiles(ctx context.Context, h *ice.Handle, prefix string, srcs []string) (int, error) {
	pushed := 0
	for _, src := range srcs {
		dst := strings.TrimRight(prefix, "/") + "/" + filepath.Base(src)
		if samePlace(src, dst) {
			continue
		}
		local := stripFileScheme(src)
		data, err := os.ReadFile(local)
		if err != nil {
			return pushed, fmt.Errorf("push %s: %w", filepath.Base(src), err)
		}
		if err := h.WriteFile(ctx, dst, data); err != nil {
			return pushed, fmt.Errorf("push %s to %s: %w", filepath.Base(src), dst, err)
		}
		pushed++
	}
	return pushed, nil
}
