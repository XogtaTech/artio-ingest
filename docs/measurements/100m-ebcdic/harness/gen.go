// Generate a wide EBCDIC mainframe extract and the copybook that describes it.
//
// Both come out of the same table below, because a copybook that disagrees with
// its data file by one byte decodes every record after the first field into
// plausible-looking rubbish, and nothing reports an error.
//
// The shape is meant to look like a real card-issuer customer file: a hundred
// fields, a mix of DISPLAY text, DISPLAY numerics and packed decimal, and three
// columns that have to be protected.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"strings"
)

// cp037 for the characters this file uses. A generator that wrote ASCII and
// called it EBCDIC would make the whole measurement meaningless, so the table
// is explicit rather than assumed.
func ebcdic(c byte) byte {
	switch {
	case c == ' ':
		return 0x40
	case c == '-':
		return 0x60
	case c >= '0' && c <= '9':
		return 0xF0 + (c - '0')
	case c >= 'A' && c <= 'I':
		return 0xC1 + (c - 'A')
	case c >= 'J' && c <= 'R':
		return 0xD1 + (c - 'J')
	case c >= 'S' && c <= 'Z':
		return 0xE2 + (c - 'S')
	}
	return 0x40
}

type kind int

const (
	text    kind = iota // PIC X(n)
	display             // PIC 9(n)
	packed              // PIC S9(p)V9(s) COMP-3
)

type field struct {
	name    string
	k       kind
	n       int // text/display: bytes. packed: total digits
	scale   int // packed only
	protect bool
}

// layout is the record, once. Widths are chosen so the record lands near half a
// kilobyte, which is an ordinary size for this kind of file.
func layout() []field {
	fs := []field{
		{name: "CUST-ID", k: display, n: 10},
		{name: "CARD-NUMBER", k: text, n: 16, protect: true},
		{name: "SSN", k: text, n: 9, protect: true},
		{name: "PHONE", k: text, n: 10, protect: true},
	}
	for i := 1; i <= 30; i++ {
		fs = append(fs, field{name: fmt.Sprintf("TXT-%02d", i), k: text, n: 6})
	}
	for i := 1; i <= 40; i++ {
		fs = append(fs, field{name: fmt.Sprintf("NUM-%02d", i), k: display, n: 4})
	}
	for i := 1; i <= 26; i++ {
		fs = append(fs, field{name: fmt.Sprintf("AMT-%02d", i), k: packed, n: 7, scale: 2})
	}
	return fs
}

func (f field) bytes() int {
	switch f.k {
	case packed:
		return (f.n + 2) / 2 // p digits plus a sign nibble, two nibbles a byte
	default:
		return f.n
	}
}

func (f field) pic() string {
	switch f.k {
	case text:
		return fmt.Sprintf("PIC X(%d)", f.n)
	case display:
		return fmt.Sprintf("PIC 9(%d)", f.n)
	default:
		return fmt.Sprintf("PIC S9(%d)V9(%d) COMP-3", f.n-f.scale, f.scale)
	}
}

func copybook(fs []field) string {
	var b strings.Builder
	b.WriteString("       01  CUSTOMER-RECORD.\n")
	for _, f := range fs {
		b.WriteString(fmt.Sprintf("           05  %-16s %s.\n", f.name, f.pic()))
	}
	return b.String()
}

// cards is how many distinct card numbers the file holds.
//
// It matters because the two protections have opposite sensitivities to it.
// FF1 is arithmetic per value, so a repeated card costs exactly what a fresh
// one costs. A vault token is a round trip and a stored assignment, so a file
// with a million distinct cards and one with fifty million are different jobs
// entirely — the vault mints once per distinct value and reads the rest. Making
// every row a different card would measure a case no card file has ever been.
var cards int64 = 1_000_000

// customers is how many distinct CUST-IDs the file holds; 0 keeps one per row.
//
// It matters for the same reason cards does, on the other vault. A per-subject
// key is minted once per distinct customer, so one customer per row asks
// Keyring to mint a key for every record — a hundred million keys for a file
// whose million cards say it has about a million customers. With -customers
// equal to -cards each customer owns one card, as in an issuer's file.
var customers int64

// cardBase shifts the card range, so two generated files can hold card numbers
// that have never been seen before and neither benefits from the other having
// been loaded first.
var cardBase int64

// writeField lays one field into buf, which is exactly its width.
func writeField(buf []byte, f field, seq int64) {
	switch f.k {
	case text:
		var s string
		switch f.name {
		case "CARD-NUMBER":
			s = fmt.Sprintf("%016d", 4111111111110000+cardBase+seq%cards)
		case "SSN":
			s = fmt.Sprintf("%09d", 100000000+seq%800000000)
		case "PHONE":
			s = fmt.Sprintf("%010d", 2125550000+seq%9000000)
		default:
			s = fmt.Sprintf("%0*d", f.n, seq%1000000)
		}
		if len(s) > f.n {
			s = s[:f.n]
		}
		for i := 0; i < f.n; i++ {
			if i < len(s) {
				buf[i] = ebcdic(s[i])
			} else {
				buf[i] = 0x40
			}
		}
	case display:
		v := seq % pow10(f.n)
		if f.name == "CUST-ID" && customers > 0 {
			v = seq % customers
		}
		s := fmt.Sprintf("%0*d", f.n, v)
		for i := 0; i < f.n; i++ {
			buf[i] = ebcdic(s[i])
		}
	case packed:
		// Packed decimal: one digit per nibble, sign in the low nibble of the
		// last byte. 0xC is positive.
		v := seq % pow10(f.n)
		digits := fmt.Sprintf("%0*d", f.n, v)
		w := f.bytes()
		for i := range buf[:w] {
			buf[i] = 0
		}
		// Fill from the right: last nibble is the sign, then digits backwards.
		pos := len(digits) - 1
		buf[w-1] = 0x0C
		for bi := w - 1; bi >= 0 && pos >= 0; bi-- {
			// high nibble of this byte
			buf[bi] |= (digits[pos] - '0') << 4
			pos--
			if pos < 0 {
				break
			}
			if bi == 0 {
				break
			}
			// low nibble of the byte to the left
			buf[bi-1] |= digits[pos] - '0'
			pos--
		}
	}
}

func pow10(n int) int64 {
	v := int64(1)
	for i := 0; i < n; i++ {
		v *= 10
	}
	return v
}

func main() {
	rows := flag.Int64("rows", 1000, "records to write")
	dataPath := flag.String("data", "", "EBCDIC output path")
	cbPath := flag.String("copybook", "", "copybook output path")
	flag.Int64Var(&cards, "cards", 1000000, "distinct card numbers in the file")
	flag.Int64Var(&customers, "customers", 0, "distinct CUST-IDs in the file (0: one per row)")
	flag.Int64Var(&cardBase, "card-base", 0, "shift the card range by this much")
	seqBase := flag.Int64("seq-base", 0,
		"the record number this file starts at. One generator writes about a\n\tmillion rows a second, so a file of a billion takes a quarter of an hour\n\tof one core; N generators with -seq-base 0, R, 2R ... write slices that\n\tconcatenate into exactly the file one generator would have written,\n\tbecause every field is a function of the record number and nothing else.")
	flag.Parse()

	fs := layout()
	width := 0
	for _, f := range fs {
		width += f.bytes()
	}

	if *cbPath != "" {
		if err := os.WriteFile(*cbPath, []byte(copybook(fs)), 0o644); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	}
	fmt.Fprintf(os.Stderr, "%d fields, %d bytes/record, %d rows = %.2f GiB\n",
		len(fs), width, *rows, float64(width)*float64(*rows)/(1<<30))

	if *dataPath == "" {
		return
	}
	out, err := os.Create(*dataPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	defer out.Close()
	w := bufio.NewWriterSize(out, 8<<20)

	rec := make([]byte, width)
	for r := *seqBase; r < *seqBase+*rows; r++ {
		off := 0
		for _, f := range fs {
			writeField(rec[off:off+f.bytes()], f, r)
			off += f.bytes()
		}
		if _, err := w.Write(rec); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
	}
	if err := w.Flush(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
