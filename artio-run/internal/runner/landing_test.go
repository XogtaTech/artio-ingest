package runner

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

func feedContract(pattern string) *contract.Contract {
	c := &contract.Contract{Name: "card-txn"}
	c.Source.Kind = "unload"
	c.Source.Data = pattern
	return c
}

func TestLandingTakesTheOldestFileNotYetIngestedThenNothing(t *testing.T) {
	dir := t.TempDir()
	state := filepath.Join(dir, "state")
	for _, f := range []string{"card_txn_day2.dat", "card_txn_day1.dat", "other.txt"} {
		if err := os.WriteFile(filepath.Join(dir, f), []byte(f), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	c := feedContract(filepath.Join(dir, "card_txn_day*.dat"))

	landed, pattern, err := resolveLanding(c, state, "")
	if err != nil || pattern == "" || filepath.Base(landed) != "card_txn_day1.dat" {
		t.Fatalf("first run: %q %q %v", landed, pattern, err)
	}
	if err := os.MkdirAll(filepath.Join(state, c.Name), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := recordLanded(state, c.Name, landed, "run-1"); err != nil {
		t.Fatal(err)
	}
	landed, _, err = resolveLanding(c, state, "")
	if err != nil || filepath.Base(landed) != "card_txn_day2.dat" {
		t.Fatalf("second run: %q %v", landed, err)
	}
	if err := recordLanded(state, c.Name, landed, "run-2"); err != nil {
		t.Fatal(err)
	}
	landed, pattern, err = resolveLanding(c, state, "")
	if err != nil || landed != "" || pattern == "" {
		t.Fatalf("third run should find nothing: %q %q %v", landed, pattern, err)
	}

	// A re-landed file — same name, different content — is new again.
	if err := os.WriteFile(filepath.Join(dir, "card_txn_day1.dat"), []byte("corrected, longer"), 0o644); err != nil {
		t.Fatal(err)
	}
	landed, _, _ = resolveLanding(c, state, "")
	if filepath.Base(landed) != "card_txn_day1.dat" {
		t.Fatalf("re-landed file not picked up: %q", landed)
	}
}

func TestLandingLeavesAPlainPathAloneAndHonoursTheOverride(t *testing.T) {
	dir := t.TempDir()
	one := filepath.Join(dir, "one.dat")
	if err := os.WriteFile(one, []byte("x"), 0o644); err != nil {
		t.Fatal(err)
	}
	landed, pattern, err := resolveLanding(feedContract(one), dir, "")
	if err != nil || landed != "" || pattern != "" {
		t.Fatalf("plain path: %q %q %v", landed, pattern, err)
	}
	landed, _, err = resolveLanding(feedContract(filepath.Join(dir, "*.dat")), dir, one)
	if err != nil || landed != one {
		t.Fatalf("override: %q %v", landed, err)
	}
	if _, _, err := resolveLanding(feedContract(filepath.Join(dir, "*.dat")), dir, filepath.Join(dir, "missing.dat")); err == nil {
		t.Fatal("an override that does not exist must be refused")
	}
	cc := withSourceFile(feedContract("p*"), one)
	if cc.Source.Data != one {
		t.Fatalf("withSourceFile: %q", cc.Source.Data)
	}
}

func TestArchiveMovesIngestedFilesAndLeavesTheRest(t *testing.T) {
	dir := t.TempDir()
	state := filepath.Join(dir, "state")
	landing := filepath.Join(dir, "landing")
	archive := filepath.Join(dir, "archive")
	if err := os.MkdirAll(landing, 0o755); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"card_txn_2026-09-01.dat", "card_txn_2026-09-02.dat"} {
		if err := os.WriteFile(filepath.Join(landing, f), []byte(f), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	c := feedContract(filepath.Join(landing, "card_txn_*.dat"))
	if err := os.MkdirAll(filepath.Join(state, c.Name), 0o755); err != nil {
		t.Fatal(err)
	}
	landed, _, _ := resolveLanding(c, state, "")
	if err := recordLanded(state, c.Name, landed, "run-1"); err != nil {
		t.Fatal(err)
	}
	moved, err := Archive(state, c.Name, archive)
	if err != nil || len(moved) != 1 || filepath.Base(moved[0].To) != "card_txn_2026-09-01.dat" {
		t.Fatalf("moved %v, %v", moved, err)
	}
	if _, err := os.Stat(filepath.Join(landing, "card_txn_2026-09-02.dat")); err != nil {
		t.Fatal("the file not yet ingested must stay where it landed")
	}
	if _, err := os.Stat(filepath.Join(landing, "card_txn_2026-09-01.dat")); err == nil {
		t.Fatal("the ingested file must be gone from the landing directory")
	}
	// Idempotent: a second archive moves nothing.
	moved, err = Archive(state, c.Name, archive)
	if err != nil || len(moved) != 0 {
		t.Fatalf("second archive: %v, %v", moved, err)
	}
	// And the ledger still refuses the archived file's day for re-ingest? No —
	// it is gone from the landing; the next run takes day 2.
	landed, _, _ = resolveLanding(c, state, "")
	if filepath.Base(landed) != "card_txn_2026-09-02.dat" {
		t.Fatalf("next run should take day 2, got %q", landed)
	}
}

func TestArchiveFileMovesTheRunsFileAndRecordsIt(t *testing.T) {
	dir := t.TempDir()
	state := filepath.Join(dir, "state")
	src := filepath.Join(dir, "landing", "card_txn_2026-09-03.dat")
	if err := os.MkdirAll(filepath.Dir(src), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(src, []byte("day three"), 0o644); err != nil {
		t.Fatal(err)
	}
	dest, err := archiveFile(state, "card-txn", src, "run-3", filepath.Join(dir, "archive"))
	if err != nil || filepath.Base(dest) != "card_txn_2026-09-03.dat" {
		t.Fatalf("dest %q, %v", dest, err)
	}
	if _, err := os.Stat(src); err == nil {
		t.Fatal("the file must be gone from the landing directory")
	}
	l, err := readLedger(state, "card-txn")
	if err != nil || len(l.Files) != 1 || l.Files[0].ArchivedTo != dest || l.Files[0].RunID != "run-3" {
		t.Fatalf("ledger %+v, %v", l, err)
	}
}
