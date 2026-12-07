// Package legacyenv honours the variables this product had before it was
// called Artio.
//
// Before release it was called Snook, and its variables were SNOOK_*. They are
// still honoured: each SNOOK_X without an ARTIO_X beside it is copied across
// before anything reads the environment, with a one-line warning so the
// deployment gets updated. Child processes inherit the copy.
//
// A command opts in with a blank import:
//
//	import _ "github.com/xogtatech/artio-ingest/artio-legacyenv"
//
// The copy runs in this package's init. An imported package is initialised
// before the package that imports it, so it happens before anything in the
// command's own package — its init functions and its package-level variables —
// can read the environment.
//
// It is one module of its own, with nothing beyond the standard library, so
// that every command in this repository can require it without pulling in
// anything else; it used to be copied into each of them.
package legacyenv

import (
	"fmt"
	"io"
	"os"
	"strings"
)

func init() { Copy(os.Stderr) }

// Copy sets ARTIO_X from SNOOK_X for every SNOOK_X whose ARTIO_X is unset, and
// writes one deprecation warning per copied variable to warn. An ARTIO_X that
// is already set, even to the empty string, is never overwritten.
func Copy(warn io.Writer) {
	for _, kv := range os.Environ() {
		name, value, _ := strings.Cut(kv, "=")
		rest, ok := strings.CutPrefix(name, "SNOOK_")
		if !ok {
			continue
		}
		if _, set := os.LookupEnv("ARTIO_" + rest); set {
			continue
		}
		os.Setenv("ARTIO_"+rest, value)
		fmt.Fprintf(warn, "warning: %s is deprecated and will be removed; set ARTIO_%s instead\n", name, rest)
	}
}
