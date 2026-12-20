package runner

import (
	"crypto/md5"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"strconv"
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
	if err != nil || m.DataFile != "" || m.Records != nil || len(m.Digests) != 0 || m.Bytes != nil {
		t.Fatalf("%+v %v", m, err)
	}
	if err := m.verifyDigest("/nonexistent"); err != nil {
		t.Fatalf("no digest, nothing to check: %v", err)
	}
	if err := m.verifyRecords(42); err != nil {
		t.Fatalf("no count, nothing to check: %v", err)
	}
}

func TestMarkerReconcilesSizeAndAnyDigestItNames(t *testing.T) {
	dir := t.TempDir()
	data := filepath.Join(dir, "feed.dat")
	body := []byte("what the mainframe sent")
	if err := os.WriteFile(data, body, 0o644); err != nil {
		t.Fatal(err)
	}
	// nosemgrep: go.lang.security.audit.crypto.use_of_weak_crypto.use-of-md5 -- _test.go only: md5 computes the expected digest of a fixture body, to test that a control file's MD5 checksum is reconciled
	md := md5.Sum(body)
	marker := filepath.Join(dir, "feed.ctl")
	doc := `{"file":"feed.dat","record_count":"7","size":` + strconv.Itoa(len(body)) + `,"checksum":"MD5:` + strings.ToUpper(hex.EncodeToString(md[:])) + `","algorithm":"MD5","crc32":"` + fmt.Sprintf("%08x", crc32.ChecksumIEEE(body)) + `"}`
	if err := os.WriteFile(marker, []byte(doc), 0o644); err != nil {
		t.Fatal(err)
	}
	m, err := readMarker(marker)
	if err != nil {
		t.Fatal(err)
	}
	if m.DataFile != data || m.Records == nil || *m.Records != 7 || m.Bytes == nil || *m.Bytes != int64(len(body)) {
		t.Fatalf("%+v", m)
	}
	if m.Digests["md5"] != hex.EncodeToString(md[:]) || m.Digests["crc32"] == "" {
		t.Fatalf("digests: %v", m.Digests)
	}
	checks, err := m.reconcileFile(data)
	if err != nil {
		t.Fatalf("all should match: %v", err)
	}
	if len(checks) != 3 || checks[0].Check != "bytes" || checks[1].Check != "crc32" || checks[2].Check != "md5" {
		t.Fatalf("checks: %+v", checks)
	}
	for _, c := range checks {
		if !c.OK || c.Expected != c.Actual {
			t.Fatalf("check %+v", c)
		}
	}
	rc, err := m.reconcileRecords(7)
	if err != nil || rc == nil || !rc.OK {
		t.Fatalf("%+v %v", rc, err)
	}
	var r Reconciliation
	r.add(checks...)
	r.add(*rc)
	if !r.OK || len(r.Checks) != 4 {
		t.Fatalf("%+v", r)
	}
	// One byte more: the size check fails and says so, the digests are still reported.
	if err := os.WriteFile(data, append(body, '\n'), 0o644); err != nil {
		t.Fatal(err)
	}
	checks, err = m.reconcileFile(data)
	if err == nil || !strings.Contains(err.Error(), "says bytes") {
		t.Fatalf("a longer file must be refused by its size, got %v", err)
	}
	if len(checks) != 3 || checks[0].OK || checks[2].OK {
		t.Fatalf("every check reported, none ok: %+v", checks)
	}
	r = Reconciliation{}
	r.add(checks...)
	if r.OK {
		t.Fatal("a failed check fails the reconciliation")
	}
	// A checksum without an algorithm, or with one we do not know, is refused up front.
	bad := filepath.Join(dir, "bad.ctl")
	os.WriteFile(bad, []byte(`{"checksum":"abc"}`), 0o644)
	if _, err := readMarker(bad); err == nil || !strings.Contains(err.Error(), "without an algorithm") {
		t.Fatalf("got %v", err)
	}
	os.WriteFile(bad, []byte(`{"checksum":"abc","algorithm":"whirlpool"}`), 0o644)
	if _, err := readMarker(bad); err == nil || !strings.Contains(err.Error(), "not one of") {
		t.Fatalf("got %v", err)
	}
	os.WriteFile(bad, []byte(`{"records":"five hundred"}`), 0o644)
	if _, err := readMarker(bad); err == nil || !strings.Contains(err.Error(), "not a whole number") {
		t.Fatalf("got %v", err)
	}
}

// The control file is the sender's: the data file it names must stay within
// the feed, never reach elsewhere on the host.
func TestMarkerDataFileStaysWithinTheFeed(t *testing.T) {
	dir := t.TempDir()
	landing := filepath.Join(dir, "landing")
	ctl := filepath.Join(landing, "ctl")
	if err := os.MkdirAll(ctl, 0o755); err != nil {
		t.Fatal(err)
	}
	pattern := filepath.Join(landing, "card_txn_*.dat")
	for _, tc := range []struct {
		dataFile string
		ok       bool
	}{
		{"card_txn_2026-09-04.dat", true},                          // beside the control file
		{"sub/card_txn_2026-09-04.dat", true},                      // below it
		{filepath.Join(landing, "card_txn_2026-09-04.dat"), true},  // matched by the contract's pattern
		{"../card_txn_2026-09-04.dat", true},                       // .. that lands in the pattern
		{"../../secrets.json", false},                              // .. out of the feed
		{"/etc/passwd", false},                                     // absolute, elsewhere
		{filepath.Join(landing, "other", "card_txn_x.dat"), false}, // not the pattern
	} {
		marker := filepath.Join(ctl, "feed.ctl")
		doc := fmt.Sprintf(`{"data_file":%q}`, tc.dataFile)
		if err := os.WriteFile(marker, []byte(doc), 0o644); err != nil {
			t.Fatal(err)
		}
		m, err := readMarker(marker)
		if err != nil {
			t.Fatal(err)
		}
		err = m.dataFileWithin(pattern)
		if tc.ok && err != nil {
			t.Errorf("%s: refused: %v", tc.dataFile, err)
		}
		if !tc.ok && err == nil {
			t.Errorf("%s: accepted a data file outside the feed", tc.dataFile)
		}
	}
	// A literal source path is accepted as itself.
	m := &Marker{Path: filepath.Join(ctl, "feed.ctl"), DataFile: filepath.Join(dir, "fixed.dat")}
	if err := m.dataFileWithin(filepath.Join(dir, "fixed.dat")); err != nil {
		t.Errorf("the contract's own source path: %v", err)
	}
}
