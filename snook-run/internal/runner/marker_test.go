package runner

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestMarkerNamesTheDataFileAndChecksWhatItPromises(t *testing.T) {
	dir := t.TempDir()
	data := filepath.Join(dir, "card_txn_2026-09-04.dat")
	if err := os.WriteFile(data, []byte("day four"), 0o644); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte("day four"))
	marker := filepath.Join(dir, "card_txn_2026-09-04.ctl")
	if err := os.WriteFile(marker, []byte(`{"data_file":"card_txn_2026-09-04.dat","business_date":"2026-09-04","records":3,"sha256":"`+hex.EncodeToString(sum[:])+`"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	m, err := readMarker(marker)
	if err != nil || m.DataFile != data || m.BusinessDate != "2026-09-04" || m.Records == nil || *m.Records != 3 {
		t.Fatalf("%+v %v", m, err)
	}
	if err := m.verifyDigest(data); err != nil {
		t.Fatalf("digest should match: %v", err)
	}
	if err := m.verifyRecords(3); err != nil {
		t.Fatalf("count should match: %v", err)
	}
	if err := m.verifyRecords(2); err == nil || !strings.Contains(err.Error(), "says 3 records") {
		t.Fatalf("a short file must be refused, got %v", err)
	}
	if err := os.WriteFile(data, []byte("day four, truncated"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := m.verifyDigest(data); err == nil {
		t.Fatal("a changed file must be refused by its digest")
	}
	if _, err := readMarker(filepath.Join(dir, "missing.ctl")); err == nil {
		t.Fatal("a missing marker is an error")
	}
}

func TestMarkerWithoutPromisesIsJustTheEvent(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(dir, "go.ctl")
	if err := os.WriteFile(marker, []byte(`{"business_date":"2026-09-04"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	m, err := readMarker(marker)
	if err != nil || m.DataFile != "" || m.Records != nil || m.SHA256 != "" {
		t.Fatalf("%+v %v", m, err)
	}
	if err := m.verifyDigest("/nonexistent"); err != nil {
		t.Fatalf("no digest, nothing to check: %v", err)
	}
	if err := m.verifyRecords(42); err != nil {
		t.Fatalf("no count, nothing to check: %v", err)
	}
}
