package example_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/XogtaTech/artio-connect"
	"github.com/XogtaTech/artio-connect/example"
)

func write(t *testing.T, body string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "f.tsv")
	if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}

	return path
}

// The suite is the test. A connector's own assertions are about its format;
// these are about whether it behaves like every other connector in the cases
// nobody demonstrates.
func TestConformance(t *testing.T) {
	connect.Verify(t, example.Open, []connect.Fixture{
		{
			Name:   "ordinary rows",
			Config: connect.Config{Kind: "tsv", Location: write(t, "id\tcity\n1\tLondon\n2\tLeeds\n")},
			Want: []connect.Row{
				{Values: []string{"1", "London"}, Present: []bool{true, true}},
				{Values: []string{"2", "Leeds"}, Present: []bool{true, true}},
			},
		},
		{
			Name:   "a header and nothing else",
			Config: connect.Config{Kind: "tsv", Location: write(t, "id\tcity\n")},
			Want:   nil,
		},
		{
			// The case the present slice exists for. A short line means the
			// trailing column was not provided; an explicit empty field means
			// it was provided and is blank. Downstream those are a NULL and an
			// empty string, and a connector that collapses them has decided
			// something the contract was supposed to decide.
			Name:   "absent is not empty",
			Config: connect.Config{Kind: "tsv", Location: write(t, "id\tcity\n1\t\n2\n")},
			Want: []connect.Row{
				{Values: []string{"1", ""}, Present: []bool{true, true}},
				{Values: []string{"2", ""}, Present: []bool{true, false}},
			},
		},
	})
}

func TestItRegistersItself(t *testing.T) {
	r, err := connect.Lookup("tsv")
	if err != nil {
		t.Fatal(err)
	}
	if r.Contract != connect.Version {
		t.Errorf("registered against contract v%d, platform speaks v%d",
			r.Contract, connect.Version)
	}
}
