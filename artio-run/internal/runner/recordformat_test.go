package runner

import (
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

func unloadContract(recordFormat string) *contract.Contract {
	c := tokenizingContract()
	c.Source = contract.Source{
		Kind: "unload", Data: "/data/cust.dat", Copybook: "/data/cust.cpy",
		CodePage: "cp037", Encoding: "ebcdic", RecordFormat: recordFormat,
	}
	return c
}

// The framing has to reach the decoder. Unpassed it defaults to fixed there,
// so a variable-length file decodes to plausible rubbish instead of failing —
// the quiet failure the encoding field was added to prevent.
func TestRecordFormatReachesTheExtract(t *testing.T) {
	argv, _, err := extractArgv(unloadContract("rdw"), "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-record-format"); got != "rdw" {
		t.Fatalf("-record-format=%q, want rdw; argv=%v", got, argv)
	}
}

// Load fills the framing in, so argv states it. A contract that never went
// through Load says nothing, and the runner must not invent an answer.
func TestUnsetRecordFormatIsNotPassed(t *testing.T) {
	argv, _, err := extractArgv(unloadContract(""), "/run/m.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-record-format"); got != "" {
		t.Fatalf("unset framing became %q; argv=%v", got, argv)
	}
}
