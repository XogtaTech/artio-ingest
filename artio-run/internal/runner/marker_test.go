package runner

import (
	"crypto/md5"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"runtime"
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
	// The files exist: the check resolves and opens what it admits.
	for _, f := range []string{
		filepath.Join(ctl, "card_txn_2026-09-04.dat"),
		filepath.Join(ctl, "sub", "card_txn_2026-09-04.dat"),
		filepath.Join(landing, "card_txn_2026-09-04.dat"),
		filepath.Join(landing, "other", "card_txn_x.dat"),
		filepath.Join(dir, "fixed.dat"),
		filepath.Join(dir, "secrets.json"),
	} {
		writeFile(t, f, "x")
	}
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

func writeFile(t *testing.T, path, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// symlinkOrSkip makes a symlink, skipping where the platform will not let
// this user (Windows without developer mode or the privilege).
func symlinkOrSkip(t *testing.T, target, link string) {
	t.Helper()
	if err := os.Symlink(target, link); err != nil {
		if runtime.GOOS == "windows" {
			t.Skipf("symlinks unavailable: %v", err)
		}
		t.Fatal(err)
	}
}

func markerNaming(t *testing.T, ctl, dataFile string) *Marker {
	t.Helper()
	marker := filepath.Join(ctl, "feed.ctl")
	if err := os.WriteFile(marker, []byte(fmt.Sprintf(`{"data_file":%q}`, dataFile)), 0o644); err != nil {
		t.Fatal(err)
	}
	m, err := readMarker(marker)
	if err != nil {
		t.Fatal(err)
	}
	return m
}

// The check is on the file a name resolves to, not on the name: a symlink
// planted in the landing directory that points outside the feed is refused;
// one that points at another file inside it is followed, and the run reads
// the resolved file.
func TestMarkerDataFileSymlinkIsJudgedByItsTarget(t *testing.T) {
	dir := t.TempDir()
	landing := filepath.Join(dir, "landing")
	pattern := filepath.Join(landing, "card_txn_*.dat")
	secret := filepath.Join(dir, "secrets.json")
	inside := filepath.Join(landing, "card_txn_2026-09-04.dat")
	writeFile(t, secret, "secret")
	writeFile(t, inside, "rows")

	symlinkOrSkip(t, secret, filepath.Join(landing, "card_txn_evil.dat"))
	symlinkOrSkip(t, inside, filepath.Join(landing, "today.dat"))
	symlinkOrSkip(t, dir, filepath.Join(landing, "up"))

	for _, name := range []string{"card_txn_evil.dat", "up/secrets.json"} {
		m := markerNaming(t, landing, name)
		if err := m.dataFileWithin(pattern); err == nil {
			t.Errorf("%s: a symlink out of the feed was admitted", name)
		}
	}

	m := markerNaming(t, landing, "today.dat")
	if err := m.dataFileWithin(pattern); err != nil {
		t.Fatalf("a symlink to a file inside the feed: %v", err)
	}
	want, _ := filepath.EvalSymlinks(inside)
	if got, _ := filepath.EvalSymlinks(m.resolved); got != want {
		t.Errorf("resolved %s, want %s", m.resolved, inside)
	}
	f, err := m.open(m.resolved)
	if err != nil {
		t.Fatalf("open the admitted file: %v", err)
	}
	f.Close()
}

// A file swapped in after the check, a symlink to outside the feed included,
// is not the pinned file: opening it is refused.
func TestMarkerDataFileSwappedAfterTheCheckIsRefused(t *testing.T) {
	dir := t.TempDir()
	landing := filepath.Join(dir, "landing")
	pattern := filepath.Join(landing, "card_txn_*.dat")
	data := filepath.Join(landing, "card_txn_2026-09-04.dat")
	secret := filepath.Join(dir, "secrets.json")
	writeFile(t, data, "rows")
	writeFile(t, secret, "secret")

	m := markerNaming(t, landing, "card_txn_2026-09-04.dat")
	if err := m.dataFileWithin(pattern); err != nil {
		t.Fatal(err)
	}
	if err := m.stillPinned(); err != nil {
		t.Fatalf("unchanged file: %v", err)
	}
	if err := os.Remove(data); err != nil {
		t.Fatal(err)
	}
	symlinkOrSkip(t, secret, data)
	if f, err := m.open(m.resolved); err == nil {
		f.Close()
		t.Fatal("a symlink swapped in after the check was opened")
	}
	if err := m.stillPinned(); err == nil {
		t.Fatal("stillPinned did not notice the swap")
	}
	// A plain file swapped in is refused too: it is not the file checked.
	if err := os.Remove(data); err != nil {
		t.Fatal(err)
	}
	writeFile(t, data, "other rows")
	if err := m.stillPinned(); err == nil {
		t.Fatal("a replaced file passed as the checked one")
	}
}
