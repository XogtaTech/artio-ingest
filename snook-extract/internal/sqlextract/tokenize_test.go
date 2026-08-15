package sqlextract

import (
	"bytes"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	_ "modernc.org/sqlite"
)

// stubTok stands in for tokstage: enough to drive the write path, and able to
// fail on demand.
type stubTok struct {
	names   []string
	failOn  string
	applied int
}

func (s *stubTok) Names() []string { return s.names }

func (s *stubTok) Protects(col string) bool {
	for _, n := range s.names {
		if strings.EqualFold(n, col) {
			return true
		}
	}
	return false
}

func (s *stubTok) Apply(col, value string) (string, error) {
	if value == s.failOn {
		return "", fmt.Errorf("refusing %q", value)
	}
	s.applied++
	return "XX" + strings.Repeat("*", len(value)-2), nil
}

func patientDB(t *testing.T) *sql.DB {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(t.TempDir(), "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.Exec(`
		CREATE TABLE patient (id INTEGER, ssn TEXT, note TEXT);
		INSERT INTO patient VALUES
			(1, '962-75-2585', 'first'),
			(2, '750-12-3203', 'second'),
			(3, NULL, 'third');`); err != nil {
		t.Fatal(err)
	}
	return db
}

// The claim this platform makes is that cleartext never reaches disk. The way
// to test a claim about a file is to read the file.
func TestNoCleartextIsEverWritten(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}}

	rows, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100, tok)
	if err != nil {
		t.Fatal(err)
	}
	if rows != 3 {
		t.Fatalf("rows = %d, want 3", rows)
	}
	if tok.applied != 2 {
		t.Errorf("applied to %d values, want 2 (the third is NULL)", tok.applied)
	}

	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	// Parquet is Snappy-compressed, but short strings survive verbatim in the
	// data pages, so a literal scan is a real check rather than a gesture.
	for _, secret := range []string{"962-75-2585", "750-12-3203"} {
		if bytes.Contains(raw, []byte(secret)) {
			t.Errorf("the source value %q is in the written file", secret)
		}
	}
	// And the column that was not protected still is not, so the test would
	// notice a stage that simply mangled everything.
	if !bytes.Contains(raw, []byte("first")) {
		t.Error("an unprotected column was altered")
	}
}

// A refusal mid-stream must stop the run. Continuing would write the remaining
// rows and leave a file that is partly protected and wholly trusted.

func TestARefusalStopsTheRun(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"ssn"}, failOn: "750-12-3203"}

	_, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100, tok)
	if err == nil {
		t.Fatal("the write completed despite the stage refusing a value")
	}
	if !strings.Contains(err.Error(), "row 2") {
		t.Errorf("the error should say which row: %v", err)
	}
}

// A column the contract says is protected but the query does not return would
// otherwise produce a file that is fully in the clear and fully trusted.
func TestAProtectedColumnMustBePresent(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"card_number"}}

	_, _, err := Extract(db, "SELECT id, ssn FROM patient", out, 100, tok)
	if err == nil {
		t.Fatal("a missing protected column was accepted")
	}
	if !strings.Contains(err.Error(), "card_number") {
		t.Errorf("the error should name the column: %v", err)
	}
}

// An integer column never passes the string branch, so it would be written
// untouched while the contract claimed it was protected.
func TestANonTextProtectedColumnIsRefused(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"id"}}

	_, _, err := Extract(db, "SELECT id, ssn FROM patient", out, 100, tok)
	if err == nil {
		t.Fatal("an integer column declared protected was accepted")
	}
	if !strings.Contains(err.Error(), "text") {
		t.Errorf("the error should explain why: %v", err)
	}
}

// Case-insensitive: the contract names source columns and engines disagree.
func TestProtectionMatchesColumnNamesCaseInsensitively(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")
	tok := &stubTok{names: []string{"SSN"}}

	if _, _, err := Extract(db, "SELECT ssn FROM patient", out, 100, tok); err != nil {
		t.Fatal(err)
	}
	if tok.applied != 2 {
		t.Errorf("applied to %d values, want 2", tok.applied)
	}
}

// Nothing declared means nothing changes: the ordinary path must be untouched.
func TestNoTokenizerLeavesEverythingAlone(t *testing.T) {
	db := patientDB(t)
	out := filepath.Join(t.TempDir(), "out.parquet")

	if _, _, err := Extract(db, "SELECT id, ssn, note FROM patient", out, 100, nil); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(raw, []byte("962-75-2585")) {
		t.Error("a contract declaring no protection should write the source values")
	}
}
