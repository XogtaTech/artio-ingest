package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-decode/config"
	"github.com/xogtatech/artio-ingest/artio-decode/convert"
)

const varCopybook = `      01  CARD-TXN.
          05  CARD-NUMBER    PIC X(16).
          05  MERCHANT       PIC X(12).
          05  ITEM-COUNT     PIC 9(1).
          05  TXN-ITEM   OCCURS 1 TO 3 TIMES DEPENDING ON ITEM-COUNT.
              10  ITEM-DESC  PIC X(6).
`

// cp037 for the characters this fixture uses. A table beats a dependency for
// digits, capitals and space.
func toEBCDIC(s string) []byte {
	out := make([]byte, len(s))
	for i, r := range []byte(s) {
		switch {
		case r == ' ':
			out[i] = 0x40
		case r >= '0' && r <= '9':
			out[i] = 0xF0 + (r - '0')
		case r >= 'A' && r <= 'I':
			out[i] = 0xC1 + (r - 'A')
		case r >= 'J' && r <= 'R':
			out[i] = 0xD1 + (r - 'J')
		case r >= 'S' && r <= 'Z':
			out[i] = 0xE2 + (r - 'S')
		default:
			panic("fixture character outside the table: " + string(r))
		}
	}
	return out
}

func pad(s string, n int) string {
	for len(s) < n {
		s += " "
	}
	return s[:n]
}

// Records of three different lengths, each framed by a 4-byte RDW whose
// big-endian length counts itself.
func variableLengthFile(t *testing.T) (dataPath, copybookPath string) {
	t.Helper()
	dir := t.TempDir()
	dataPath = filepath.Join(dir, "cardtxn.dat")
	copybookPath = filepath.Join(dir, "cardtxn.cpy")

	var buf bytes.Buffer
	for i, rec := range varFixture {
		body := pad(rec.pan, 16) + pad(rec.merchant, 12) +
			fmt.Sprintf("%d", len(rec.items))
		for _, d := range rec.items {
			body += pad(d, 6)
		}
		payload := toEBCDIC(body)
		var rdw [4]byte
		binary.BigEndian.PutUint16(rdw[:2], uint16(len(payload)+4))
		buf.Write(rdw[:])
		buf.Write(payload)
		if want := 29 + 6*len(rec.items); len(payload) != want {
			t.Fatalf("record %d is %d bytes, want %d", i, len(payload), want)
		}
	}
	if err := os.WriteFile(dataPath, buf.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(copybookPath, []byte(varCopybook), 0o600); err != nil {
		t.Fatal(err)
	}
	return dataPath, copybookPath
}

var varFixture = []struct {
	pan, merchant string
	items         []string
}{
	{"4111111111111111", "ACME HARDWR", []string{"WIDGET", "BOLT"}},
	{"4222222222222222", "CITY TRANS", []string{"FARE"}},
	{"4333333333333333", "EAST GROCER", []string{"MILK", "BREAD", "APPLES"}},
}

// The descriptors are big-endian and count themselves. cfgFor built a bare
// config.Config literal, so both were false and every RDW read failed with
// "short RDW record" — the framing flag was accepted and then unusable.
func TestCfgForCarriesTheDescriptorDefaults(t *testing.T) {
	cfg, err := cfgFor("cp037", "ebcdic", "", "rdw")
	if err != nil {
		t.Fatal(err)
	}
	if cfg.RecordFormat != config.FormatRDW {
		t.Fatalf("record format is %v, want RDW", cfg.RecordFormat)
	}
	for _, c := range []struct {
		name string
		got  bool
	}{
		{"IsRDWBigEndian", cfg.IsRDWBigEndian},
		{"IsBDWBigEndian", cfg.IsBDWBigEndian},
		{"IsRDWPartOfRecordLength", cfg.IsRDWPartOfRecordLength},
		{"VariableSizeOccurs", cfg.VariableSizeOccurs},
	} {
		if !c.got {
			t.Errorf("%s is false; a zero-valued struct says the opposite of the "+
				"decoder's own default", c.name)
		}
	}
	if cfg.EBCDICCodePage != "cp037" {
		t.Errorf("code page is %q, want cp037", cfg.EBCDICCodePage)
	}
}

// An empty code page must not overwrite the default with nothing — the risk of
// building the config from Default() and then assigning over it.
func TestAnEmptyCodePageKeepsTheDefault(t *testing.T) {
	cfg, err := cfgFor("", "", "", "")
	if err != nil {
		t.Fatal(err)
	}
	if cfg.EBCDICCodePage == "" {
		t.Fatal("code page blanked by an empty argument")
	}
	if cfg.RecordFormat != config.FormatFixed {
		t.Fatalf("unset framing is %v, want fixed", cfg.RecordFormat)
	}
}

// End to end on a file whose records really do differ in length.
func TestAVariableLengthFileDecodesToItsRealRecords(t *testing.T) {
	dataPath, copybookPath := variableLengthFile(t)
	cfg, err := cfgFor("cp037", "ebcdic", "", "rdw")
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(t.TempDir(), "out.parquet")
	rows, err := convert.RunFilesWithConfig(copybookPath, dataPath, out, cfg)
	if err != nil {
		t.Fatalf("decoding a variable-length file: %v", err)
	}
	if rows != len(varFixture) {
		t.Fatalf("decoded %d rows, the file holds %d records", rows, len(varFixture))
	}
}

// The same file read as fixed. It must not report success: the row count comes
// from dividing the file by a width no record has, so every field is shifted
// and the PAN column holds bytes from wherever the drift landed.
func TestTheSameFileReadAsFixedDoesNotSucceed(t *testing.T) {
	dataPath, copybookPath := variableLengthFile(t)
	cfg, err := cfgFor("cp037", "ebcdic", "", "fixed")
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(t.TempDir(), "out.parquet")
	rows, err := convert.RunFilesWithConfig(copybookPath, dataPath, out, cfg)
	if err == nil && rows == len(varFixture) {
		t.Fatal("fixed framing read a variable-length file as if it were correct")
	}
}
