package main

import (
	"bytes"
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-decode/config"
)

func frame(payload []byte) []byte {
	var d [4]byte
	binary.BigEndian.PutUint16(d[:2], uint16(len(payload)+4))
	return append(d[:], payload...)
}

// A V file: each record framed by its own descriptor.
func rdwBytes(records ...string) []byte {
	var b bytes.Buffer
	for _, r := range records {
		b.Write(frame(toEBCDIC(r)))
	}
	return b.Bytes()
}

// A VB file: records framed inside blocks, blocks framed in turn.
func bdwBytes(blocks ...[]string) []byte {
	var b bytes.Buffer
	for _, blk := range blocks {
		var inner bytes.Buffer
		for _, r := range blk {
			inner.Write(frame(toEBCDIC(r)))
		}
		b.Write(frame(inner.Bytes()))
	}
	return b.Bytes()
}

func TestSniffTellsTheThreeFramingsApart(t *testing.T) {
	for _, tc := range []struct {
		name string
		data []byte
		want framing
	}{
		{"v format", rdwBytes("AAAA11", "BBBB22", "CCCC33", "DDDD44"), framingRDW},
		{"v format, differing lengths",
			rdwBytes("AAAA11", "BB", "CCCCCCCC33", "DD44"), framingRDW},
		{"vb format", bdwBytes(
			[]string{"AAAA11", "BBBB22"},
			[]string{"CCCC33"},
			[]string{"DDDD44", "EEEE55", "FFFF66"},
			[]string{"GGGG77"}), framingBDW},
		{"fixed text is not a descriptor",
			toEBCDIC(strings.Repeat("4111111111111111ACME     ", 40)), framingUnknown},
		{"too few frames to be sure", rdwBytes("AAAA11", "BBBB22"), framingUnknown},
		{"empty", nil, framingUnknown},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := sniffFraming(tc.data); got != tc.want {
				t.Fatalf("sniffed %v, want %v", got, tc.want)
			}
		})
	}
}

func writeTemp(t *testing.T, data []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "d.dat")
	if err := os.WriteFile(p, data, 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func cfgWith(t *testing.T, format string) config.Config {
	t.Helper()
	cfg, err := cfgFor("cp037", "ebcdic", "", format)
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}

// The failure this exists for: a blocked file read as rdw takes each block for
// one record, returns one row per block and exit 0. On the measured fixture
// that was 158 rows from 1000 records, with nothing said.
func TestABlockedFileIsRefusedWhenDeclaredRDW(t *testing.T) {
	path := writeTemp(t, bdwBytes(
		[]string{"AAAA11", "BBBB22"},
		[]string{"CCCC33"},
		[]string{"DDDD44", "EEEE55"},
		[]string{"FFFF66"}))

	err := checkFraming(path, cfgWith(t, "rdw"), false)
	if err == nil {
		t.Fatal("a blocked file passed as rdw")
	}
	if !strings.Contains(err.Error(), "bdw") {
		t.Fatalf("refusal does not name the right framing: %v", err)
	}
}

func TestTheDeclaredFramingPassesWhenItMatches(t *testing.T) {
	blocked := writeTemp(t, bdwBytes(
		[]string{"AAAA11", "BBBB22"}, []string{"CCCC33"},
		[]string{"DDDD44", "EEEE55"}, []string{"FFFF66"}))
	if err := checkFraming(blocked, cfgWith(t, "bdw"), false); err != nil {
		t.Fatalf("bdw file refused as bdw: %v", err)
	}
	v := writeTemp(t, rdwBytes("AAAA11", "BB", "CCCCCCCC33", "DD44"))
	if err := checkFraming(v, cfgWith(t, "rdw"), false); err != nil {
		t.Fatalf("v file refused as rdw: %v", err)
	}
}

// The silent case from the fixed default: a V file whose bodies are all the
// same size divides evenly, so reading it as fixed reports success.
func TestAVariableFileIsRefusedWhenDeclaredFixed(t *testing.T) {
	path := writeTemp(t, rdwBytes("AAAA11", "BBBB22", "CCCC33", "DDDD44"))
	err := checkFraming(path, cfgWith(t, "fixed"), false)
	if err == nil {
		t.Fatal("a V file passed as fixed")
	}
	if !strings.Contains(err.Error(), "rdw") {
		t.Fatalf("refusal does not name the right framing: %v", err)
	}
}

// Every fixed extract that runs today has to keep running. A false positive
// here breaks working pipelines, which is worse than the bug being fixed.
func TestAFixedFileIsNotRefused(t *testing.T) {
	path := writeTemp(t,
		toEBCDIC(strings.Repeat("4111111111111111ACME HARDWARE       ", 50)))
	if err := checkFraming(path, cfgWith(t, "fixed"), false); err != nil {
		t.Fatalf("fixed file refused: %v", err)
	}
}

// Gzip cannot be read from the head without inflating it, and a file the
// sniffer cannot read confidently stays the operator's call.
func TestUnreadableInputIsNotRefused(t *testing.T) {
	path := writeTemp(t, rdwBytes("AAAA11", "BBBB22", "CCCC33", "DDDD44"))
	if err := checkFraming(path, cfgWith(t, "fixed"), true); err != nil {
		t.Fatalf("gzip input refused on a sniff it could not do: %v", err)
	}
	if err := checkFraming(filepath.Join(t.TempDir(), "absent.dat"),
		cfgWith(t, "rdw"), false); err != nil {
		t.Fatalf("missing file refused here instead of by the decoder: %v", err)
	}
}
