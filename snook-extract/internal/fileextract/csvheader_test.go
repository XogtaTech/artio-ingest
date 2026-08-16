package fileextract

import (
	"os"
	"path/filepath"
	"testing"
)

func writeCSV(t *testing.T, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "in.csv")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func rows(t *testing.T, s *csvSource) [][]string {
	t.Helper()
	var out [][]string
	for {
		rec, _, err := s.next()
		if err != nil {
			return out
		}
		out = append(out, append([]string(nil), rec...))
	}
}

// The first row of a headerless file is data, and it has to be read before the
// column count is known. Losing it would be invisible: the extract succeeds,
// the row counts look plausible, and one record per file is gone.
func TestNoHeaderKeepsTheFirstRow(t *testing.T) {
	path := writeCSV(t, "1,alice,90\n2,bob,80\n3,carol,70\n")

	s, err := newCSVSource(path, CSVOptions{NoHeader: true})
	if err != nil {
		t.Fatal(err)
	}
	defer s.close()

	if got, want := s.columns(), []string{"c1", "c2", "c3"}; len(got) != len(want) {
		t.Fatalf("columns = %v, want %v", got, want)
	}
	for i, name := range []string{"c1", "c2", "c3"} {
		if s.columns()[i] != name {
			t.Errorf("column %d is %q, want %q", i, s.columns()[i], name)
		}
	}

	got := rows(t, s)
	if len(got) != 3 {
		t.Fatalf("read %d rows, want 3 — the first row was consumed as a header", len(got))
	}
	if got[0][1] != "alice" {
		t.Errorf("first row is %v, want it to start the data", got[0])
	}
	if got[2][1] != "carol" {
		t.Errorf("last row is %v", got[2])
	}
}

// The default is unchanged: the first row names the columns.
func TestHeaderIsStillTheDefault(t *testing.T) {
	path := writeCSV(t, "id,name,score\n1,alice,90\n")

	s, err := newCSVSource(path, CSVOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer s.close()

	if s.columns()[1] != "name" {
		t.Errorf("columns = %v, want them from the header row", s.columns())
	}
	if got := rows(t, s); len(got) != 1 {
		t.Fatalf("read %d rows, want 1", len(got))
	}
}

// A file whose separator is not a comma, which is the other half of why these
// files cannot be read today.
func TestDelimiterIsConfigurable(t *testing.T) {
	path := writeCSV(t, "1|alice|90\n2|bob|80\n")

	s, err := newCSVSource(path, CSVOptions{NoHeader: true, Delimiter: '|'})
	if err != nil {
		t.Fatal(err)
	}
	defer s.close()

	got := rows(t, s)
	if len(got) != 2 {
		t.Fatalf("read %d rows, want 2", len(got))
	}
	if got[0][1] != "alice" || got[1][1] != "bob" {
		t.Errorf("rows = %v; the delimiter was not applied", got)
	}
}

// Headerless and empty is a different failure from headerless and unreadable,
// and the message should not blame a header the file was never going to have.
func TestEmptyHeaderlessFileSaysSo(t *testing.T) {
	path := writeCSV(t, "")

	_, err := newCSVSource(path, CSVOptions{NoHeader: true})
	if err == nil {
		t.Fatal("an empty file was accepted")
	}
	if want := "first row"; !contains(err.Error(), want) {
		t.Errorf("error is %q, want it to mention %q rather than a header", err, want)
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
