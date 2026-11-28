package main

import (
	"fmt"
	"os"
	"strings"
)

// Before release this product was called Snook, and its variables were
// SNOOK_*. They are still honoured: each SNOOK_X without an ARTIO_X beside it
// is copied across before anything reads the environment, with a one-line
// warning so the deployment gets updated. Child processes inherit the copy.
func init() { copyLegacyEnv() }

func copyLegacyEnv() {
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
		fmt.Fprintf(os.Stderr, "warning: %s is deprecated and will be removed; set ARTIO_%s instead\n", name, rest)
	}
}
