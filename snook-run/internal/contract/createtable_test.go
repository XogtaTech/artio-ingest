package contract

import (
	"os"
	"path/filepath"
	"testing"

	"gopkg.in/yaml.v3"
)

// Creating a table in a governed catalog is a decision. These pin that it is
// recorded in the document that gets reviewed, rather than being a property of
// how a run happens to behave.

func TestCreateIfAbsentIsOffUnlessAsked(t *testing.T) {
	// The default has to be the safe one: a mistyped table name in a contract
	// that never asked should stop the run, not invent a table next to the one
	// that was meant.
	c := patientContract()
	if c.Destination.CreateIfAbsent {
		t.Fatal("a contract creates tables without having asked")
	}
	if err := c.Validate(); err != nil {
		t.Fatalf("default contract rejected: %v", err)
	}
}

func TestCreateIfAbsentSurvivesTheRoundTrip(t *testing.T) {
	// It only works if it reaches the loader, and it only reaches the loader if
	// it survives being written and read back.
	c := patientContract()
	c.Destination.CreateIfAbsent = true
	out, err := yaml.Marshal(c)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "c.yaml")
	if err := os.WriteFile(path, out, 0o644); err != nil {
		t.Fatal(err)
	}
	back, err := Load(path)
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	if !back.Destination.CreateIfAbsent {
		t.Fatal("create_if_absent was lost between writing and reading")
	}
}

func TestCreateIfAbsentIsNotPartOfTheFingerprint(t *testing.T) {
	// The fingerprint answers "did the source schema change". Whether we are
	// allowed to make the destination is not a fact about the source, and
	// folding it in would make turning this on look like drift on every
	// existing pipeline.
	plain := patientContract()
	creating := patientContract()
	creating.Destination.CreateIfAbsent = true
	if plain.Fingerprint() != creating.Fingerprint() {
		t.Fatal("asking to create the table changed the schema fingerprint")
	}
}
