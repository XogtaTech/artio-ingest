package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/XogtaTech/snook-run/internal/contract"
)

// fakeLoad puts a snook-load on the path that answers the catalog question the
// way the test wants, so the preflight is exercised without a live catalog.
func fakeLoad(t *testing.T, stdout string, exitCode int) Options {
	t.Helper()
	dir := t.TempDir()
	script := "#!/bin/sh\n"
	if stdout != "" {
		script += "printf '%s' '" + stdout + "'\n"
	} else {
		script += "echo 'connection refused' >&2\n"
	}
	script += "exit " + string(rune('0'+exitCode)) + "\n"
	path := filepath.Join(dir, "snook-load")
	if err := os.WriteFile(path, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return Options{BinDir: dir}
}

func catalogContract() *contract.Contract {
	c := &contract.Contract{Name: "card_txn"}
	c.Destination.Catalog.Provider = "rest"
	c.Destination.Catalog.URI = "http://localhost:8181"
	c.Destination.Table = "raw.card_txn"
	return c
}

// The run that made this necessary spent 196 seconds and wrote 24GB across 183
// shards before failing with "Table does not exist". The same question, asked
// of the same catalog through the same binary, takes 69ms.
func TestAMissingTableIsRefusedBeforeTheExtract(t *testing.T) {
	c := catalogContract()
	err := preflightDestination(c, fakeLoad(t, `{"table":"raw.card_txn","exists":false}`, 0))
	if err == nil {
		t.Fatal("a run was allowed to extract into a table that does not exist")
	}
	for _, want := range []string{"raw.card_txn", "create_if_absent"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("refusal does not mention %q: %v", want, err)
		}
	}
}

// The contract said the table may be created, so its absence is not a problem
// and there is nothing to ask.
func TestCreateIfAbsentSkipsTheQuestion(t *testing.T) {
	c := catalogContract()
	c.Destination.CreateIfAbsent = true
	// A binary that would fail if it were run at all.
	if err := preflightDestination(c, fakeLoad(t, "", 1)); err != nil {
		t.Fatalf("create_if_absent still asked, and failed: %v", err)
	}
}

func TestAnExistingTablePasses(t *testing.T) {
	c := catalogContract()
	if err := preflightDestination(c, fakeLoad(t, `{"table":"raw.card_txn","exists":true}`, 0)); err != nil {
		t.Fatalf("an existing table was refused: %v", err)
	}
}

// A catalog that cannot be reached is the other precondition worth knowing
// before the extract runs, and for the same reason.
func TestAnUnreachableCatalogIsRefusedEarly(t *testing.T) {
	err := preflightDestination(catalogContract(), fakeLoad(t, "", 1))
	if err == nil {
		t.Fatal("a run was allowed to extract against a catalog that is not answering")
	}
	if !strings.Contains(err.Error(), "not answering") {
		t.Fatalf("refusal does not say the catalog is unreachable: %v", err)
	}
}

// Exit 2 is snook-load saying it did not understand the request, which is what
// a binary older than the catalog verb does. Not being able to ask is not the
// same as being told no, and failing every run against a version skew would be
// worse than the gap this check closes.
func TestABinaryThatCannotAnswerIsNotTreatedAsARefusal(t *testing.T) {
	if err := preflightDestination(catalogContract(), fakeLoad(t, "", 2)); err != nil {
		t.Fatalf("an old snook-load failed the run instead of being skipped: %v", err)
	}
}

// A files destination is a prefix, and a prefix that does not exist is created
// by writing to it. There is nothing to ask and no binary to ask it with.
func TestAFilesDestinationIsNotAsked(t *testing.T) {
	c := &contract.Contract{Name: "snap"}
	c.Destination.LandedPrefix = "file:///tmp/landed"
	if err := preflightDestination(c, Options{BinDir: "/nonexistent"}); err != nil {
		t.Fatalf("a files destination was preflighted: %v", err)
	}
}
