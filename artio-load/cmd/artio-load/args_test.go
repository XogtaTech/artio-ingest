package main

import (
	"io"
	"os"
	"strings"
	"testing"
)

// An argument that is not a flag stopped Go's flag package, and every flag
// after it was dropped without a word. It is refused by name.
func TestAStrayArgumentIsRefusedByName(t *testing.T) {
	for name, f := range map[string]func([]string) int{
		"append":    runAppend,
		"snapshot":  runSnapshot,
		"upsert":    runUpsert,
		"catalog":   runCatalog,
		"watermark": runWatermark,
	} {
		r, w, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		saved := os.Stderr
		os.Stderr = w
		code := f([]string{"stray", "-h"})
		w.Close()
		os.Stderr = saved
		out, _ := io.ReadAll(r)
		if code != 2 || !strings.Contains(string(out), `unexpected argument "stray"`) {
			t.Errorf("%s: exit %d: %s", name, code, out)
		}
	}
}
