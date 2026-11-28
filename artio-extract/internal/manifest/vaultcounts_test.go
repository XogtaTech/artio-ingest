package manifest

import (
	"encoding/json"
	"testing"
)

// "The vault assigned nothing" and "nobody asked the vault" are different
// facts, and a reload of an already-loaded file is precisely the case that
// mints zero — so the ambiguous case is the ordinary one, not a corner.
//
// This was wrong on the first attempt: the counts were plain ints with
// omitempty, and a 10M-row reload reported no mint count at all rather than a
// mint count of zero.
func TestZeroMintsAreRecordedRatherThanOmitted(t *testing.T) {
	zero, tenM := int64(0), int64(10_000_000)
	raw, err := json.Marshal(TokenStats{
		Mode: "vault-token", ValuesTokenized: tenM, ValuesSent: tenM,
		ValuesMinted: &zero, ValuesLookedUp: &tenM,
	})
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	v, present := got["values_minted"]
	if !present {
		t.Fatalf("a reported zero was dropped from the manifest: %s", raw)
	}
	if v.(float64) != 0 {
		t.Errorf("values_minted = %v, want 0", v)
	}
	if got["values_looked_up"].(float64) != 10_000_000 {
		t.Errorf("values_looked_up = %v", got["values_looked_up"])
	}
}

// An endpoint that reports nothing must leave the manifest silent, rather than
// stating as fact that no card was minted.
func TestUnreportedCountsStayOutOfTheManifest(t *testing.T) {
	raw, err := json.Marshal(TokenStats{
		Mode: "vault-token", ValuesTokenized: 100, ValuesSent: 100,
	})
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"values_minted", "values_looked_up"} {
		if _, present := got[k]; present {
			t.Errorf("%s was asserted when the vault reported nothing: %s", k, raw)
		}
	}
	if got["values_sent"].(float64) != 100 {
		t.Errorf("values_sent should still be recorded: %s", raw)
	}
}
