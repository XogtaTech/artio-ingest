package main

import (
	"io"
	"os"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runner"
)

// A run whose rows committed and whose evidence did not exits 3, not 1, and
// its message tells whoever reads it not to send the rows again and how to
// finish the evidence alone.
func TestACommittedRunExitsThreeAndSaysDoNotResend(t *testing.T) {
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stderr
	os.Stderr = w
	code := reportCommitted(runner.RunState{
		RunID: "01a2-run", RunDir: "/state/c/runs/20261220T000000Z",
		Data: runner.DataCommitted, Checkpoint: runner.CheckpointPublished,
		Evidence: runner.EvidenceFailed, EvidenceError: "mkdir /evidence: read-only file system",
		RowsMustNotBeResent: true,
	}, "contracts/c.yaml")
	w.Close()
	os.Stderr = saved
	out, _ := io.ReadAll(r)

	if code != 3 {
		t.Errorf("exit %d, want 3", code)
	}
	for _, want := range []string{
		"DO NOT RESEND",
		"data: committed, checkpoint: published, evidence: failed",
		"artio-run evidence retry /state/c/runs/20261220T000000Z -contract contracts/c.yaml",
	} {
		if !strings.Contains(string(out), want) {
			t.Errorf("message lacks %q:\n%s", want, out)
		}
	}
}
