// Generate the awkward case, not the easy one.
//
// The usual mainframe demo is a fixed-length flat file, which is the CSV of
// EBCDIC: every record is the same size, so a record boundary is arithmetic and
// the whole file can be split and decoded in parallel without looking at it.
//
// Real extracts are not that. This writes the shape that actually turns up:
//
//   - RDW variable-length records. Every record carries its own length, so
//     boundaries have to be read rather than computed, and the file cannot be
//     split without scanning it. That also rules out -decode-workers, which
//     needs fixed-format records by construction.
//   - OCCURS DEPENDING ON. A counter field decides how many transaction groups
//     follow, so no two records need be the same length and the layout of byte
//     N depends on data read earlier in the same record.
//   - COMP-3 packed decimal, signed, including negative amounts, so the sign
//     nibble is exercised rather than assumed (0xC positive, 0xD negative).
//   - PCI and PII columns, so all four protection modes have somewhere to land.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"
)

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

func ebc(s string, width int) []byte {
	out := make([]byte, width)
	for i := 0; i < width; i++ {
		if i < len(s) {
			out[i] = ebcdic(s[i])
		} else {
			out[i] = 0x40 // EBCDIC space
		}
	}
	return out
}

// comp3 encodes v (already scaled to an integer) as packed decimal in the given
// number of bytes. Two digits per byte, sign in the low nibble of the last.
func comp3(v int64, bytesWide int) []byte {
	neg := v < 0
	if neg {
		v = -v
	}
	digits := bytesWide*2 - 1
	d := make([]byte, digits)
	for i := digits - 1; i >= 0; i-- {
		d[i] = byte(v % 10) // #nosec G115 -- demo/benchmark data generator, never shipped in a product binary; seed reinterpretation, digit or byte packing of small bounded values
		v /= 10
	}
	out := make([]byte, bytesWide)
	for i := 0; i < digits; i++ {
		if i%2 == 0 {
			out[i/2] |= d[i] << 4
		} else {
			out[i/2] |= d[i]
		}
	}
	if neg {
		out[bytesWide-1] |= 0x0D
	} else {
		out[bytesWide-1] |= 0x0C
	}
	return out
}

const copybook = `       01  TXN-RECORD.
           05  CUST-ID          PIC 9(10).
           05  CARD-NUMBER      PIC X(16).
           05  SSN              PIC X(9).
           05  PHONE            PIC X(10).
           05  CUST-NAME        PIC X(20).
           05  BRANCH-CD        PIC X(6).
           05  TXN-COUNT        PIC 9(2).
           05  TXN-GROUP OCCURS 1 TO 8 TIMES DEPENDING ON TXN-COUNT.
               10  TXN-CODE     PIC X(4).
               10  TXN-AMOUNT   PIC S9(9)V99 COMP-3.
               10  TXN-DATE     PIC X(8).
`

var names = []string{"SMITH", "NG", "PATEL", "GARCIA", "OKAFOR", "KIM", "ROSSI",
	"DUBE", "WONG", "OSEI", "HAIDER", "LOPEZ", "MURPHY", "SATO", "IVANOV"}
var codes = []string{"POS ", "ATM ", "XFER", "FEE ", "REFD", "INT ", "CHQ ", "DDR "}

func main() {
	rows := flag.Int64("rows", 1000, "detail records to write")
	cards := flag.Int64("cards", 500000, "distinct card numbers")
	dataPath := flag.String("data", "", "EBCDIC output path")
	cbPath := flag.String("copybook", "", "copybook output path")
	flag.Parse()

	if *cbPath != "" {
		if err := os.WriteFile(*cbPath, []byte(copybook), 0o644); err != nil { // #nosec G306 -- demo/benchmark data generator, never shipped in a product binary; writes synthetic, non-sensitive output
			panic(err)
		}
	}

	f, err := os.Create(*dataPath)
	if err != nil {
		panic(err)
	}
	defer f.Close()
	w := bufio.NewWriterSize(f, 1<<22)
	defer w.Flush()

	var total int64
	for i := int64(0); i < *rows; i++ {
		// 1..8 groups, varying per record: this is what makes the record
		// length data-dependent rather than constant.
		n := int(i%8) + 1

		body := make([]byte, 0, 128)
		body = append(body, ebc(fmt.Sprintf("%010d", i), 10)...)
		body = append(body, ebc(fmt.Sprintf("41111111111%05d", i%*cards), 16)...)
		body = append(body, ebc(fmt.Sprintf("%09d", 100000000+i%900000000), 9)...)
		body = append(body, ebc(fmt.Sprintf("212555%04d", i%10000), 10)...)
		body = append(body, ebc(names[i%int64(len(names))], 20)...)
		body = append(body, ebc(fmt.Sprintf("BR%04d", i%1000), 6)...)
		body = append(body, ebc(fmt.Sprintf("%02d", n), 2)...)

		for g := 0; g < n; g++ {
			amt := (i*100 + int64(g)*7) % 100000000
			if (i+int64(g))%5 == 0 { // exercise the negative sign nibble
				amt = -amt
			}
			body = append(body, ebc(codes[(int(i)+g)%len(codes)], 4)...)
			body = append(body, comp3(amt, 6)...) // S9(9)V99 -> 11 digits + sign
			body = append(body, ebc(fmt.Sprintf("2026%02d%02d", 1+i%12, 1+i%28), 8)...)
		}

		// RDW: 2-byte big-endian length including the 4-byte descriptor.
		l := len(body) + 4
		if _, err := w.Write([]byte{byte(l >> 8), byte(l), 0, 0}); err != nil { // #nosec G115 -- demo/benchmark data generator, never shipped in a product binary; seed reinterpretation, digit or byte packing of small bounded values
			panic(err)
		}
		if _, err := w.Write(body); err != nil {
			panic(err)
		}
		total += int64(l)
	}
	fmt.Printf("%d variable-length RDW records, %d bytes (%.2f GiB), 1-8 ODO groups each\n",
		*rows, total, float64(total)/(1<<30))
}
