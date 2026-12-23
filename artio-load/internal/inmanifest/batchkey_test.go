package inmanifest

import "testing"

// What the batch key must and must not see.
//
// It is the identity a replay guard rests on, so it has two duties that pull
// against each other: it has to survive everything that changes between two
// extractions of one window (or a rerun double-loads), and it has to change
// with everything that makes a different batch (or a real batch is silently
// refused as a replay). Each row below is one of those two duties.
func manifest(mut func(*Manifest)) *Manifest {
	m := &Manifest{Tool: "artio-extract", Mode: "append", Table: "raw.ledger"}
	m.Output.Path = "/runs/2026-09-08T01/extract.parquet"
	m.Output.Rows = 2
	m.Output.SHA256 = "sha256:aaa"
	m.Schema.Fingerprint = "sha256:fp"
	m.Chain.PrevManifestSHA256 = "sha256:prev"
	m.Watermark = &struct {
		Column string `json:"column"`
		Value  string `json:"value"`
	}{Column: "day", Value: "2026-09-08"}
	if mut != nil {
		mut(m)
	}
	return m
}

func TestBatchKeyIgnoresWhatIsAboutTheRun(t *testing.T) {
	base := manifest(nil).BatchKey()
	if base == "" {
		t.Fatal("a manifest with a watermark must have a batch key")
	}
	for name, mut := range map[string]func(*Manifest){
		// The extract writes its output under a path carrying the run id, and
		// records when it started. A rerun of one window differs in exactly
		// these, and must not read as a different batch.
		"output path": func(m *Manifest) { m.Output.Path = "/runs/2026-09-08T02/extract.parquet" },
		// The same rows written twice need not be byte-identical: Parquet
		// records its writer version and the row groups need not fall the same
		// way, so the file digest is not stable across extractions either.
		"output digest": func(m *Manifest) { m.Output.SHA256 = "sha256:bbb" },
		"parts":         func(m *Manifest) { m.Output.Parts = []Part{{Path: "p", Rows: 2}} },
	} {
		if got := manifest(mut).BatchKey(); got != base {
			t.Errorf("%s changed the batch key; a rerun of one window would load twice", name)
		}
	}
}

func TestBatchKeyChangesWithTheBatch(t *testing.T) {
	base := manifest(nil).BatchKey()
	for name, mut := range map[string]func(*Manifest){
		"table":     func(m *Manifest) { m.Table = "raw.other" },
		"mode":      func(m *Manifest) { m.Mode = "upsert" },
		"window":    func(m *Manifest) { m.Watermark.Value = "2026-09-09" },
		"column":    func(m *Manifest) { m.Watermark.Column = "loaded_at" },
		"row count": func(m *Manifest) { m.Output.Rows = 3 },
		// Two extracts that end at the same watermark but continue from
		// different predecessors cover different windows: one is a wider
		// catch-up of the other.
		"predecessor": func(m *Manifest) { m.Chain.PrevManifestSHA256 = "sha256:other" },
	} {
		if got := manifest(mut).BatchKey(); got == base {
			t.Errorf("%s left the batch key unchanged; a real batch would be refused as a replay", name)
		}
	}
}

// No watermark, no window, no key — and no guard beyond the file digest. Said
// out loud here because an empty key is a narrower guarantee, not a bug, and
// the guard treats "" as "no match" rather than matching every snapshot that
// also has none.
func TestNoWatermarkHasNoBatchKey(t *testing.T) {
	if got := manifest(func(m *Manifest) { m.Watermark = nil }).BatchKey(); got != "" {
		t.Errorf("a manifest with no watermark got batch key %q; there is no window to name", got)
	}
	if got := manifest(func(m *Manifest) { m.Watermark.Value = "" }).BatchKey(); got != "" {
		t.Errorf("an empty watermark got batch key %q", got)
	}
}

// Field values are length-prefixed into the digest, so no two different
// batches can be re-split into the same byte stream.
func TestBatchKeyFieldsCannotBeReSplit(t *testing.T) {
	a := manifest(func(m *Manifest) { m.Table = "raw.led"; m.Mode = "gerappend" }).BatchKey()
	b := manifest(func(m *Manifest) { m.Table = "raw.ledger"; m.Mode = "append" }).BatchKey()
	if a == b {
		t.Error("two different (table, mode) pairs share a batch key")
	}
}

// A manifest artio-run linked names the run before it, which moves on with
// every run. The same window extracted again after another run is still the
// same batch, under the key a manifest had before artio-run linked them.
func TestTheRunBeforeIsNotPartOfTheBatch(t *testing.T) {
	unlinked := manifest(func(m *Manifest) { m.Chain.PrevManifestSHA256 = "" }).BatchKey()
	for _, prev := range []string{"", "sha256:prev", "sha256:other"} {
		if got := manifest(func(m *Manifest) { m.Chain.PrevManifestSHA256 = prev }).RunBatchKey(); got != unlinked {
			t.Errorf("predecessor %q changed the key; a window extracted again would load twice", prev)
		}
	}
	if manifest(func(m *Manifest) { m.Watermark.Value = "2026-09-09" }).RunBatchKey() == unlinked {
		t.Error("the next window has the same key; its rows would be refused as a replay")
	}
	if got := manifest(func(m *Manifest) { m.Watermark = nil }).RunBatchKey(); got != "" {
		t.Errorf("no watermark, and batch key %q", got)
	}
}
