//go:build !windows

package runner

import (
	"os"
	"path/filepath"
	"testing"
)

func mode(t *testing.T, p string) os.FileMode {
	t.Helper()
	st, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	return st.Mode().Perm()
}

// A feed's archive holds the raw files the sender landed, card numbers and
// all, so other accounts on the host must not be able to enter it; the
// ledger directory is artio-run's own state, like the run directories.
func TestArchiveAndLedgerDirectoriesAreNotWorldReadable(t *testing.T) {
	dir := t.TempDir()
	state := filepath.Join(dir, "state")
	src := filepath.Join(dir, "landing", "card_txn_2026-09-03.dat")
	if err := os.MkdirAll(filepath.Dir(src), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(src, []byte("day three"), 0o644); err != nil {
		t.Fatal(err)
	}
	archive := filepath.Join(dir, "archive")
	if _, err := archiveFile(state, "card-txn", src, "run-3", archive); err != nil {
		t.Fatal(err)
	}
	if m := mode(t, archive); m&0o007 != 0 {
		t.Errorf("archive directory mode %o: other accounts can enter it", m)
	}
	if m := mode(t, filepath.Join(state, "card-txn")); m != 0o700 {
		t.Errorf("ledger directory mode %o, want 700 like the run directories", m)
	}

	moved := filepath.Join(dir, "archive-2")
	if _, err := Archive(state, "card-txn", moved); err != nil {
		t.Fatal(err)
	}
	if m := mode(t, moved); m&0o007 != 0 {
		t.Errorf("Archive directory mode %o: other accounts can enter it", m)
	}
}

// ready-for-delivery.json is read back only by artio-run itself.
func TestReadyForDeliveryIsOwnerOnly(t *testing.T) {
	dir := t.TempDir()
	if err := markReadyForDelivery(dir, "in.manifest.json", true); err != nil {
		t.Fatal(err)
	}
	if m := mode(t, filepath.Join(dir, readyForDeliveryFile)); m != 0o600 {
		t.Errorf("ready-for-delivery mode %o, want 600", m)
	}
}
