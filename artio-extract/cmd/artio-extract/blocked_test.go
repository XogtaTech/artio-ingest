package main

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"

	"github.com/xogtatech/artio-ingest/artio-decode/convert"
)

// A transaction record, which is what a PAN travels inside: text, a signed
// amount, and a variable tail. Both levels of VB vary — records within a
// block, and blocks against each other.
const blockedCopybook = `      01  CARD-TXN.
          05  CARD-NUMBER    PIC X(16).
          05  TXN-AMT        PIC S9(5)V99 COMP-3.
          05  ITEM-COUNT     PIC 9(1).
          05  TXN-ITEM   OCCURS 1 TO 3 TIMES DEPENDING ON ITEM-COUNT.
              10  ITEM-DESC  PIC X(6).
`

// comp3 packs digits two to a byte with the sign in the low nibble: 0xC
// positive, 0xD negative.
func comp3(cents int64, digits int) []byte {
	neg := cents < 0
	if neg {
		cents = -cents
	}
	s := fmt.Sprintf("%0*d", digits, cents)
	if neg {
		s += "D"
	} else {
		s += "C"
	}
	if len(s)%2 == 1 {
		s = "0" + s
	}
	out := make([]byte, len(s)/2)
	for i := range out {
		out[i] = hexNibble(s[2*i])<<4 | hexNibble(s[2*i+1])
	}
	return out
}

func hexNibble(c byte) byte {
	switch {
	case c >= '0' && c <= '9':
		return c - '0'
	case c == 'C':
		return 0xC
	case c == 'D':
		return 0xD
	}
	panic("not a packed nibble")
}

type blockedRecord struct {
	pan   string
	cents int64
	items []string
}

var blockedFixture = [][]blockedRecord{
	{
		{"4111111111111111", 12345, []string{"WIDGET", "BOLT"}},
		{"4222222222222222", 99, []string{"FARE"}},
	},
	{{"4333333333333333", -6769, []string{"MILK", "BREAD", "APPLES"}}},
	{
		{"4444444444444444", 250000, []string{"SEAT"}},
		{"4555555555555555", -1, []string{"REFUND", "FEE"}},
	},
}

func blockedFile(t *testing.T) (dataPath, copybookPath string) {
	t.Helper()
	dir := t.TempDir()
	dataPath = filepath.Join(dir, "blocked.dat")
	copybookPath = filepath.Join(dir, "blocked.cpy")

	var out bytes.Buffer
	for _, block := range blockedFixture {
		var inner bytes.Buffer
		for _, rec := range block {
			body := append([]byte{}, toEBCDIC(pad(rec.pan, 16))...)
			body = append(body, comp3(rec.cents, 7)...)
			body = append(body, toEBCDIC(fmt.Sprintf("%d", len(rec.items)))...)
			for _, d := range rec.items {
				body = append(body, toEBCDIC(pad(d, 6))...)
			}
			inner.Write(frame(body))
		}
		out.Write(frame(inner.Bytes()))
	}
	if err := os.WriteFile(dataPath, out.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(copybookPath, []byte(blockedCopybook), 0o600); err != nil {
		t.Fatal(err)
	}
	return dataPath, copybookPath
}

func readColumn(t *testing.T, path, name string) []string {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	pf, err := file.NewParquetReader(f)
	if err != nil {
		t.Fatalf("open parquet: %v", err)
	}
	defer pf.Close()
	fr, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{},
		memory.NewGoAllocator())
	if err != nil {
		t.Fatal(err)
	}
	tbl, err := fr.ReadTable(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer tbl.Release()

	for c := 0; c < int(tbl.NumCols()); c++ {
		if tbl.Schema().Field(c).Name != name {
			continue
		}
		var vals []string
		for _, chunk := range tbl.Column(c).Data().Chunks() {
			for i := 0; i < chunk.Len(); i++ {
				vals = append(vals, chunk.ValueStr(i))
			}
		}
		return vals
	}
	t.Fatalf("no column %q", name)
	return nil
}

// The whole point of VB: records inside blocks, both varying. Read as rdw this
// file returns one row per block, which is why the framing check exists.
func TestABlockedFileDecodesEveryRecordNotEveryBlock(t *testing.T) {
	dataPath, copybookPath := blockedFile(t)
	cfg, err := cfgFor("cp037", "ebcdic", "", "bdw")
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(t.TempDir(), "out.parquet")
	rows, err := convert.RunFilesWithConfig(copybookPath, dataPath, out, cfg)
	if err != nil {
		t.Fatalf("decoding a blocked file: %v", err)
	}

	var want []blockedRecord
	for _, b := range blockedFixture {
		want = append(want, b...)
	}
	if rows != len(want) {
		t.Fatalf("decoded %d rows from %d records in %d blocks",
			rows, len(want), len(blockedFixture))
	}

	pans := readColumn(t, out, "card_number")
	for i, w := range want {
		if pans[i] != w.pan {
			t.Errorf("row %d card_number = %q, want %q", i, pans[i], w.pan)
		}
	}

	// A refund is negative, and a sign lost in the packed nibble turns a
	// credit into a charge without failing.
	// Compared as a number: the decimal renders without trailing zeros, so
	// 2500.00 comes back "2500" and a string compare would fail on formatting.
	amts := readColumn(t, out, "txn_amt")
	for i, w := range want {
		got, err := strconv.ParseFloat(amts[i], 64)
		if err != nil {
			t.Errorf("row %d txn_amt %q does not parse: %v", i, amts[i], err)
			continue
		}
		if want := float64(w.cents) / 100; got != want {
			t.Errorf("row %d txn_amt = %v, want %v", i, got, want)
		}
	}
}
