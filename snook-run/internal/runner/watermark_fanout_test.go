package runner

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/XogtaTech/snook-run/internal/contract"
)

// A window committed to the destination and missed by a mirror has to be
// replayed, not skipped.
//
// The watermark moved onto the destination table so that any machine could
// ask where a contract had got to. A contract with mirrors has more than one
// destination, and the primary is not all of them: when the primary commits
// and a mirror does not, the primary's table says the window is done and the
// mirror has never seen it. Reading the primary alone advances the next
// extraction past a window one destination is still missing, and no later run
// goes back for it — the replay guard only refuses work it is offered, and
// this work is never offered again.
//
// The local manifest chain did not have this problem, by accident rather than
// design: it advances only after a wholly successful run, so a failed fan-out
// left it where it was and the retry replayed the window. Moving the fact to
// the table lost that, and this is what puts it back.
func TestAWindowAMirrorMissedIsReplayed(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const (
		primary = "https://primary.example/catalog"
		mirror  = "https://mirror.example/catalog"
	)

	// The primary has committed through 200; the mirror is still at 100,
	// which is the state a failed fan-out leaves behind.
	t.Setenv("TEST_WATERMARKS", primary+"=200,"+mirror+"=100")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary, mirror)
	got := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))

	value := flagValue(got, "-since-watermark-value")
	if value == "200" {
		t.Fatal("the next extraction would start after 200, the window the mirror never received; " +
			"it is lost, because nothing offers it again")
	}
	if value != "" {
		t.Errorf("since-watermark-value = %q; with the destinations disagreeing there is no "+
			"watermark the whole contract has reached", value)
	}
}

// When every destination has the same window, the table is the answer — which
// is the whole point of putting it there.
func TestAgreementAcrossDestinationsIsTheWatermark(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const (
		primary = "https://primary.example/catalog"
		mirror  = "https://mirror.example/catalog"
	)
	t.Setenv("TEST_WATERMARKS", primary+"=200,"+mirror+"=200")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary, mirror)
	got := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))
	if v := flagValue(got, "-since-watermark-value"); v != "200" {
		t.Errorf("since-watermark-value = %q, want 200 — every destination has it", v)
	}
	if col := flagValue(got, "-since-watermark-column"); col != "updated_at" {
		t.Errorf("since-watermark-column = %q", col)
	}
}

// A contract with one destination is unaffected: agreement is trivial.
func TestASingleDestinationStillReadsItsTable(t *testing.T) {
	dir := t.TempDir()
	binDir := filepath.Join(dir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)

	const primary = "https://primary.example/catalog"
	t.Setenv("TEST_WATERMARKS", primary+"=200")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])

	c := watermarkContract(t, dir, primary)
	got := sinceArgs(Options{BinDir: binDir}, c, filepath.Join(dir, "state", c.Name, "runs", "now"))
	if v := flagValue(got, "-since-watermark-value"); v != "200" {
		t.Errorf("since-watermark-value = %q, want 200", v)
	}
}

// watermarkContract is an incremental contract writing to the primary and to
// every further catalog named.
func watermarkContract(t *testing.T, dir, primary string, mirrors ...string) *contract.Contract {
	t.Helper()
	c := testContract(contract.FlowExtractTransferIngest, filepath.Join(dir, "in.parquet"))
	c.Name = "watermarked"
	c.Extract.WatermarkColumn = "updated_at"
	c.Destination.Catalog = contract.Catalog{Provider: "rest", URI: primary}
	for i, m := range mirrors {
		c.Destination.CatalogsAlso = append(c.Destination.CatalogsAlso, contract.AlsoCatalog{
			Name:    "mirror" + string(rune('a'+i)),
			Catalog: contract.Catalog{Provider: "rest", URI: m},
		})
	}

	return c
}

var _ = strings.TrimSpace
