// gen-txn writes the card transaction file the way a mainframe would hand it
// over: fixed-length EBCDIC (cp037) records described by a COBOL copybook it
// emits alongside, 100 fields wide, with the customer id and a Luhn-valid
// card number in every record and the merchant described in full.
//
//	gen-txn -rows 10000000 -customers 10000000 -cards 2000000 -data day1.dat -copybook card_txn.cpy
//	gen-txn -rows 2000000 ... -day 2 -data day2.dat
//
// Fields are deterministic from the transaction sequence and the day, so a
// second run reproduces the file byte for byte. Numeric fields are DISPLAY
// (zoned) or COMP-3 (packed), as a real feed mixes them.
package main

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"hash/fnv"
	"io"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- math/rand gives each transaction a generator seeded from an FNV hash of its sequence number, so a day's feed is reproducible; nothing secret comes from it
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type kind int

const (
	text   kind = iota // PIC X(n)
	num                // PIC 9(n)   zoned
	packed             // PIC S9(n)V99 COMP-3
)

type field struct {
	name  string
	kind  kind
	width int // characters for text/num; digits (incl. 2 decimals) for packed
}

func (f field) bytes() int {
	if f.kind == packed {
		return f.width/2 + 1
	}
	return f.width
}

func (f field) pic() string {
	switch f.kind {
	case text:
		return fmt.Sprintf("PIC X(%d)", f.width)
	case num:
		return fmt.Sprintf("PIC 9(%d)", f.width)
	}
	return fmt.Sprintf("PIC S9(%d)V99 COMP-3", f.width-2)
}

// layout is the 100-field record. Order matters: it is the copybook.
func buildLayout() []field {
	l := []field{
		{"TXN-ID", num, 15}, {"TXN-DATE", num, 8}, {"TXN-TIME", num, 6}, {"POST-DATE", num, 8},
		{"CUSTOMER-ID", num, 10}, {"CARD-NUMBER", text, 16}, {"CARD-EXPIRY", num, 4}, {"CARD-TYPE", text, 2},
		{"ACCOUNT-ID", num, 12}, {"BRANCH-CODE", text, 5},
		{"TXN-TYPE", text, 8}, {"TXN-STATUS", text, 8}, {"TXN-AMOUNT", packed, 11}, {"TXN-CURRENCY", text, 3},
		{"SETTLE-AMOUNT", packed, 11}, {"SETTLE-CURRENCY", text, 3}, {"FX-RATE", packed, 9}, {"FEE-AMOUNT", packed, 9},
		{"MERCHANT-ID", text, 15}, {"MERCHANT-NAME", text, 25}, {"MERCHANT-CATEGORY-CD", num, 4}, {"MERCHANT-CITY", text, 20},
		{"MERCHANT-STATE", text, 2}, {"MERCHANT-COUNTRY", text, 2}, {"MERCHANT-POSTAL", text, 7}, {"TERMINAL-ID", text, 8},
		{"ACQUIRER-ID", text, 11}, {"AUTH-CODE", text, 6}, {"RESPONSE-CD", text, 2}, {"REASON-CD", text, 4},
		{"ENTRY-MODE", text, 3}, {"POS-CONDITION", text, 2}, {"CARD-PRESENT", text, 1}, {"NETWORK", text, 4},
		{"ORIG-TXN-ID", num, 15}, {"RETURN-FLAG", text, 1}, {"DISPUTE-FLAG", text, 1}, {"FRAUD-SCORE", num, 3},
		{"RISK-BAND", text, 6}, {"CHANNEL", text, 6},
	}
	// The rest of a real feed: reference numbers, codes and amounts a
	// downstream system may or may not use, in the same three shapes.
	for i := 1; i <= 20; i++ {
		l = append(l, field{fmt.Sprintf("REF-CODE-%02d", i), text, 8})
	}
	if layoutVersion == 2 {
		// The feed's second layout, the way a mainframe feed actually
		// changes: one field the receiving side never used is retired
		// (REF-CODE-20) and one the business now wants arrives
		// (AUTH-CHANNEL, after CHANNEL). Still 100 fields, a new copybook.
		kept := l[:0]
		for _, f := range l {
			if f.name != "REF-CODE-20" {
				kept = append(kept, f)
			}
		}
		l = kept
		for i, f := range l {
			if f.name == "CHANNEL" {
				l = append(l[:i+1], append([]field{{"AUTH-CHANNEL", text, 3}}, l[i+1:]...)...)
				break
			}
		}
	}
	for i := 1; i <= 20; i++ {
		l = append(l, field{fmt.Sprintf("IND-%02d", i), num, 4})
	}
	for i := 1; i <= 20; i++ {
		l = append(l, field{fmt.Sprintf("AMT-%02d", i), packed, 9})
	}
	return l
}

var layout []field

// layoutVersion is which copybook the feed is written to: 1, or 2 from day 4.
var layoutVersion = 1

var (
	merchants = []string{"MAPLE GROCERS", "NORTHERN FUEL", "LAKEVIEW PHARMACY", "SUMMIT HARDWARE", "HARBOUR CAFE", "PRAIRIE AIRLINES", "COASTAL HOTELS", "BOREAL ELECTRONICS", "AURORA FASHION", "CAPITAL TRANSIT", "RIVER BOOKS", "PINE DINERS", "CEDAR CINEMAS", "ELM FURNITURE", "BAY TELECOM", "KING STREET GYM"}
	mccs      = []int{5411, 5541, 5912, 5200, 5812, 4511, 7011, 5732, 5651, 4111, 5942, 5814, 7832, 5712, 4814, 7997}
	cities    = []string{"TORONTO,ON", "MONTREAL,QC", "VANCOUVER,BC", "CALGARY,AB", "OTTAWA,ON", "HALIFAX,NS", "EDMONTON,AB", "WINNIPEG,MB"}
	txnTypes  = []string{"PURCHASE", "PURCHASE", "PURCHASE", "PURCHASE", "CASHADV", "RETURN", "PURCHASE", "PURCHASE"}
	networks  = []string{"VISA", "MC", "AMEX", "INTR"}
)

func cp037(c byte) byte {
	switch {
	case c == ' ':
		return 0x40
	case c == '-':
		return 0x60
	case c == '.':
		return 0x4B
	case c == ',':
		return 0x6B
	case c == '&':
		return 0x50
	case c == '/':
		return 0x61
	case c >= '0' && c <= '9':
		return 0xF0 + c - '0'
	case c >= 'A' && c <= 'I':
		return 0xC1 + c - 'A'
	case c >= 'J' && c <= 'R':
		return 0xD1 + c - 'J'
	case c >= 'S' && c <= 'Z':
		return 0xE2 + c - 'S'
	case c >= 'a' && c <= 'z':
		return cp037(c - 32)
	}
	return 0x40
}

// luhn completes a 15-digit prefix with its check digit.
func luhn(prefix string) string {
	sum := 0
	double := true
	for i := len(prefix) - 1; i >= 0; i-- {
		d := int(prefix[i] - '0')
		if double {
			d *= 2
			if d > 9 {
				d -= 9
			}
		}
		sum += d
		double = !double
	}
	return prefix + string(rune('0'+(10-sum%10)%10))
}

// cardFor is the card the sequence's customer used: a customer has one to
// three cards, drawn from a stable per-customer set, so the same PAN recurs
// across transactions and across days and the vault's tokens stay joinable.
func cardFor(customer int64, r *rand.Rand, cards int64) (pan string, expiry string, ctype string, network string) {
	h := fnv.New64a()
	n := customer%3 + 1
	fmt.Fprintf(h, "card-%d-%d", customer, r.Int63n(n))
	idx := int64(h.Sum64()%uint64(cards)) + 1 // #nosec G115 -- cards >= 1 (checkCounts refuses -cards < 1 after flag.Parse), so Sum64() % cards < cards and fits int64
	bins := []string{"453201", "411111", "521234", "555555", "374245", "601100"}
	bin := bins[idx%int64(len(bins))]
	body := fmt.Sprintf("%09d", idx%1000000000)
	if strings.HasPrefix(bin, "37") {
		// 15-digit Amex, right-padded in a 16-wide field.
		pan = luhn(bin + body[:8])
	} else {
		pan = luhn(bin + body)
	}
	exp := fmt.Sprintf("%02d%02d", 1+idx%12, 27+idx%5)
	ct := "CR"
	if idx%4 == 0 {
		ct = "DB"
	}
	return pan, exp, ct, networks[idx%int64(len(networks))]
}

func write(buf []byte, f field, s string) {
	switch f.kind {
	case text:
		for i := 0; i < f.width; i++ {
			if i < len(s) {
				buf[i] = cp037(s[i])
			} else {
				buf[i] = 0x40
			}
		}
	case num:
		s = fmt.Sprintf("%0*s", f.width, s)
		for i := 0; i < f.width; i++ {
			buf[i] = cp037(s[len(s)-f.width+i])
		}
	}
}

// writePacked writes a signed COMP-3 with two implied decimals.
func writePacked(buf []byte, f field, cents int64) {
	for i := range buf {
		buf[i] = 0
	}
	neg := cents < 0
	if neg {
		cents = -cents
	}
	digits := fmt.Sprintf("%0*d", f.width, cents)
	if len(digits) > f.width {
		digits = digits[len(digits)-f.width:]
	}
	sign := byte(0x0C)
	if neg {
		sign = 0x0D
	}
	// nibbles: d1 d2 ... dn s, right-aligned
	nib := make([]byte, 0, f.width+2)
	if (f.width+1)%2 == 1 {
		nib = append(nib, 0)
	}
	for i := 0; i < len(digits); i++ {
		nib = append(nib, digits[i]-'0')
	}
	nib = append(nib, sign)
	for i := 0; i < len(buf); i++ {
		buf[i] = nib[2*i]<<4 | nib[2*i+1]
	}
}

func main() {
	rows := flag.Int64("rows", 10_000_000, "transactions")
	customers := flag.Int64("customers", 10_000_000, "customer id range (matches the Oracle table)")
	cards := flag.Int64("cards", 2_000_000, "distinct card numbers")
	day := flag.Int("day", 1, "business day: 1 or 2; day 2 continues the transaction ids")
	data := flag.String("data", "card_txn.dat", "output data file")
	copybook := flag.String("copybook", "card_txn.cpy", "output copybook")
	layoutFlag := flag.Int("layout", 1, "the feed's record layout: 1, or 2 (REF-CODE-20 retired, AUTH-CHANNEL added after CHANNEL) — a new copybook")
	marker := flag.String("marker", "", "also write a JSON control file here: the data file's name, business date, record count, size and sha256 — what a sender writes after the data to say it is complete")
	flag.Parse()
	if err := checkCounts(*customers, *cards); err != nil {
		fmt.Fprintln(os.Stderr, "gen-txn:", err)
		os.Exit(2)
	}
	layoutVersion = *layoutFlag
	layout = buildLayout()

	recordBytes := 0
	for _, f := range layout {
		recordBytes += f.bytes()
	}
	if len(layout) != 100 {
		panic(fmt.Sprintf("layout has %d fields, want 100", len(layout)))
	}
	var cb strings.Builder
	cb.WriteString("       01  CARD-TXN-RECORD.\n")
	for _, f := range layout {
		cb.WriteString(fmt.Sprintf("           05  %-24s %s.\n", f.name, f.pic()))
	}
	if err := os.WriteFile(*copybook, []byte(cb.String()), 0o644); err != nil { // #nosec G306 -- -copybook output: the CARD-TXN-RECORD layout from buildLayout (field names and PICs, no data); 0644 so the loader can read it
		panic(err)
	}

	out, err := os.Create(*data)
	if err != nil {
		panic(err)
	}
	w := bufio.NewWriterSize(out, 8<<20)
	rec := make([]byte, recordBytes)
	start := time.Now()
	base := int64(*day-1) * 100_000_000
	date := map[int]string{1: "20260901", 2: "20260902"}[*day]
	for i := int64(1); i <= *rows; i++ {
		seq := base + i
		h := fnv.New64a()
		fmt.Fprintf(h, "txn-%d", seq)
		r := rand.New(rand.NewSource(int64(h.Sum64()))) // #nosec G115 G404 -- the uint64 FNV-1a hash of the transaction sequence is reinterpreted as an int64 seed (wraparound intended); it seeds synthetic-row generation, not a security use
		customer := 1 + r.Int63n(*customers)
		pan, exp, ctype, network := cardFor(customer, r, *cards)
		ttype := txnTypes[r.Intn(len(txnTypes))]
		amount := int64(500 + r.Intn(250000)) // cents
		if r.Intn(40) == 0 {
			amount = int64(100000 + r.Intn(900000))
		}
		status := "APPROVED"
		resp := "00"
		if r.Intn(25) == 0 {
			status, resp = "DECLINED", []string{"05", "51", "54", "61"}[r.Intn(4)]
		}
		ret := "N"
		orig := int64(0)
		if ttype == "RETURN" {
			ret = "Y"
			amount = -amount
			if seq > 1 {
				orig = 1 + r.Int63n(seq-1)
			}
		}
		m := r.Intn(len(merchants))
		city := strings.SplitN(cities[r.Intn(len(cities))], ",", 2)
		branch := fmt.Sprintf("BR%03d", 1+r.Intn(60))
		vals := map[string]string{
			"TXN-ID": fmt.Sprint(seq), "TXN-DATE": date, "TXN-TIME": fmt.Sprintf("%02d%02d%02d", r.Intn(24), r.Intn(60), r.Intn(60)), "POST-DATE": date,
			"CUSTOMER-ID": fmt.Sprint(customer), "CARD-NUMBER": pan, "CARD-EXPIRY": exp, "CARD-TYPE": ctype,
			"ACCOUNT-ID": fmt.Sprint(300000000000 + customer), "BRANCH-CODE": branch,
			"TXN-TYPE": ttype, "TXN-STATUS": status, "TXN-CURRENCY": "CAD", "SETTLE-CURRENCY": "CAD",
			"MERCHANT-ID": fmt.Sprintf("M%014d", 1000+m*7919+r.Intn(5000)), "MERCHANT-NAME": merchants[m], "MERCHANT-CATEGORY-CD": fmt.Sprint(mccs[m]),
			"MERCHANT-CITY": city[0], "MERCHANT-STATE": city[1], "MERCHANT-COUNTRY": "CA", "MERCHANT-POSTAL": fmt.Sprintf("%c%d%c%d%c%d", 'A'+r.Intn(26), r.Intn(10), 'A'+r.Intn(26), r.Intn(10), 'A'+r.Intn(26), r.Intn(10)),
			"TERMINAL-ID": fmt.Sprintf("T%07d", r.Intn(9999999)), "ACQUIRER-ID": fmt.Sprintf("ACQ%08d", 1+r.Intn(50)), "AUTH-CODE": fmt.Sprintf("%06d", r.Intn(999999)),
			"RESPONSE-CD": resp, "REASON-CD": "0000", "ENTRY-MODE": []string{"CHP", "CTL", "MAG", "ECM"}[r.Intn(4)], "POS-CONDITION": "00",
			"CARD-PRESENT": []string{"Y", "Y", "N"}[r.Intn(3)], "NETWORK": network, "ORIG-TXN-ID": fmt.Sprint(orig), "RETURN-FLAG": ret,
			"DISPUTE-FLAG": "N", "FRAUD-SCORE": fmt.Sprint(r.Intn(1000)), "RISK-BAND": []string{"LOW", "LOW", "MEDIUM", "HIGH"}[r.Intn(4)], "CHANNEL": []string{"POS", "ECOM", "ATM"}[r.Intn(3)],
			"AUTH-CHANNEL": []string{"APP", "WEB", "IVR", "POS"}[r.Intn(4)],
		}
		off := 0
		for _, f := range layout {
			b := rec[off : off+f.bytes()]
			switch {
			case f.name == "TXN-AMOUNT" || f.name == "SETTLE-AMOUNT":
				writePacked(b, f, amount)
			case f.name == "FX-RATE":
				writePacked(b, f, 100)
			case f.name == "FEE-AMOUNT":
				writePacked(b, f, int64(r.Intn(300)))
			case f.kind == packed:
				writePacked(b, f, int64(r.Intn(100000)))
			case strings.HasPrefix(f.name, "REF-CODE-"):
				write(b, f, fmt.Sprintf("R%07d", r.Intn(9999999)))
			case strings.HasPrefix(f.name, "IND-"):
				write(b, f, fmt.Sprint(r.Intn(10000)))
			default:
				write(b, f, vals[f.name])
			}
			off += f.bytes()
		}
		w.Write(rec)
	}
	w.Flush()
	out.Close()
	fmt.Fprintf(os.Stderr, "gen-txn: day %d, %d records x %d bytes (%d fields) -> %s in %s\n", *day, *rows, recordBytes, len(layout), *data, time.Since(start).Round(time.Millisecond))
	if *marker != "" {
		if err := writeMarker(*marker, *data, *day, *rows); err != nil {
			fmt.Fprintln(os.Stderr, "gen-txn: marker:", err)
			os.Exit(1)
		}
		fmt.Fprintf(os.Stderr, "gen-txn: control file -> %s\n", *marker)
	}
}

// checkCounts refuses ranges a card or customer cannot be drawn from:
// cardFor takes a hash modulo -cards and Int63n needs -customers above zero.
func checkCounts(customers, cards int64) error {
	if customers < 1 || cards < 1 {
		return fmt.Errorf("-customers and -cards must be at least 1 (got %d, %d)", customers, cards)
	}
	return nil
}

// writeMarker is the sender's word on what it sent: the control file that
// follows the data and releases the run that reads it.
func writeMarker(path, data string, day int, rows int64) error {
	f, err := os.Open(data) // #nosec G304 -- data is -data, the file this generator just wrote; read back only to sha256 it for the -marker control file
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	size, err := io.Copy(h, f)
	if err != nil {
		return err
	}
	doc := map[string]any{
		"data_file":     filepath.Base(data),
		"business_date": fmt.Sprintf("2026-09-%02d", day),
		"records":       rows,
		"bytes":         size,
		"sha256":        hex.EncodeToString(h.Sum(nil)),
		"sender":        "cards-mainframe",
		"complete":      true,
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(raw, '\n'), 0o644) // #nosec G306 -- path is -marker: a JSON control file with the data file's name, date, record count, size and sha256; 0644 like the data file, which the watcher and artio-run read
}
