package contract

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The tokenization block has two implementations: the JSON Schema in the Artio Ingest
// repository, which the authoring UI validates against, and the Go reader in
// this package, which the engine validates against. Two implementations of one
// contract drift, and the drift is silent — the UI happily writes a document the
// engine will refuse, or worse, the engine accepts one the UI would have warned
// about.
//
// So both are tested against the same corpus. testdata/schema-fixtures/ is a
// copy of Artio Ingest's api/examples/, under the same naming convention: valid-* must
// be accepted, reject-* must be refused. Artio Ingest's api/validate.py runs the schema
// over these; this runs the engine over them. A disagreement fails here.
//
// If a fixture is added there, copy it here. A fixture that exists in only one
// place is exactly the gap this guards.
func TestSchemaFixtureParity(t *testing.T) {
	dir := filepath.Join("testdata", "schema-fixtures")
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatalf("read fixtures: %v", err)
	}
	if len(entries) == 0 {
		t.Fatal("no fixtures; the parity check is vacuous")
	}

	checked := 0
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		checked++
		t.Run(e.Name(), func(t *testing.T) {
			raw, err := os.ReadFile(filepath.Join(dir, e.Name()))
			if err != nil {
				t.Fatal(err)
			}

			var block Tokenization
			if err := json.Unmarshal(raw, &block); err != nil {
				// A fixture the engine cannot even parse counts as refusal;
				// that is a legitimate way for a reject-* case to fail.
				if strings.HasPrefix(e.Name(), "reject-") {
					return
				}
				t.Fatalf("valid fixture did not parse: %v", err)
			}
			block.applyDefaults()
			err = block.Validate()

			switch {
			case strings.HasPrefix(e.Name(), "valid-"):
				if err != nil {
					t.Errorf("the schema accepts this and the engine refuses it: %v", err)
				}
			case strings.HasPrefix(e.Name(), "reject-"):
				if err == nil {
					t.Errorf("the schema refuses this and the engine accepts it — " +
						"a document the UI would block can reach a run")
				}
			default:
				t.Fatalf("fixture %q must be named valid-* or reject-*", e.Name())
			}
		})
	}
	t.Logf("checked %d fixtures against the engine", checked)
}
