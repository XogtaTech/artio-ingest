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
		"unload":  runUnload,
		"premint": runPremint,
		"sql":     runSQL,
		"kafka":   runKafka,
		"files":   runFiles,
		"connect": runConnect,
		"resync":  runResync,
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

// verify's flags may come after its arguments.
func TestVerifyTakesFlagsAfterItsArguments(t *testing.T) {
	dir := t.TempDir()
	if a, b := runVerify([]string{"-chain", dir}), runVerify([]string{dir, "-chain"}); a != b || a == 2 {
		t.Errorf("-chain first: exit %d, last: exit %d", a, b)
	}
	if code := runVerify([]string{dir}); code != 2 {
		t.Errorf("a path without -chain: exit %d, want 2", code)
	}
}
