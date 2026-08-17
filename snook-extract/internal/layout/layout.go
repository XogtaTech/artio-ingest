// Package layout describes a positional ASCII file by column positions.
//
// A flat file that is not from a mainframe still has fields at fixed offsets —
// 1 to 10 is the first name, 11 to 30 the last — and the person who has that
// file has that table, not a COBOL copybook. Asking them for a copybook asks
// them to learn a mainframe notation to read a file that has nothing to do with
// one.
//
// # Why this produces a copybook rather than a decoder
//
// snook-decode already reads positional records: it takes a copybook.Node,
// which today comes from either a COBOL copybook or a DB2 LOAD card — two
// parsers, one node. A layout is a third way of saying the same thing, so it
// becomes a copybook and everything downstream is unchanged. The decoding, the
// type handling, the trimming rules and the record framing are the ones already
// in use, rather than a second implementation that agrees with them until it
// does not.
//
// Gaps are FILLER. A layout that goes 1-10 then 21-30 is describing a file with
// ten bytes in the middle that nobody named, and the record is that wide
// whether or not anybody wants those bytes.
package layout

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

// Field is one column, by position. Start and End are 1-based and inclusive,
// which is how a layout is written down and how somebody reading a file counts.
type Field struct {
	Name  string `json:"name"`
	Start int    `json:"start"`
	End   int    `json:"end"`
}

// Len is the field's width in bytes.
func (f Field) Len() int { return f.End - f.Start + 1 }

// Parse reads a layout from JSON and returns the fields in position order.
func Parse(spec string) ([]Field, error) {
	var fields []Field
	if err := json.Unmarshal([]byte(spec), &fields); err != nil {
		return nil, fmt.Errorf("layout: %w", err)
	}
	if len(fields) == 0 {
		return nil, fmt.Errorf("layout: no fields")
	}
	sort.SliceStable(fields, func(i, j int) bool { return fields[i].Start < fields[j].Start })

	seen := map[string]bool{}
	prevEnd := 0
	for i, f := range fields {
		switch {
		case strings.TrimSpace(f.Name) == "":
			return nil, fmt.Errorf("layout: field %d has no name", i+1)
		case f.Start < 1:
			return nil, fmt.Errorf("layout: %s starts at %d; positions are 1-based",
				f.Name, f.Start)
		case f.End < f.Start:
			return nil, fmt.Errorf("layout: %s ends at %d before it starts at %d",
				f.Name, f.End, f.Start)
		case f.Start <= prevEnd:
			// Overlapping fields mean one byte belongs to two columns, which
			// is a mistake in the layout rather than a shape a file can have.
			return nil, fmt.Errorf(
				"layout: %s starts at %d, inside the field that ends at %d",
				f.Name, f.Start, prevEnd)
		}
		key := strings.ToUpper(strings.TrimSpace(f.Name))
		if seen[key] {
			return nil, fmt.Errorf("layout: %s appears twice", f.Name)
		}
		seen[key] = true
		prevEnd = f.End
	}
	return fields, nil
}

// Copybook renders the layout as a COBOL copybook, which is what the decoder
// takes. Every field is PIC X: a positional text file declares no types, and
// inventing one here would put a guess in the contract that drift detection
// would then enforce — the same reason the CSV reader treats every column as
// text.
func Copybook(fields []Field, record string) string {
	if strings.TrimSpace(record) == "" {
		record = "LAYOUT-RECORD"
	}
	var b strings.Builder
	fmt.Fprintf(&b, "      01  %s.\n", cobolName(record))

	prevEnd, filler := 0, 0
	for _, f := range fields {
		if gap := f.Start - prevEnd - 1; gap > 0 {
			filler++
			fmt.Fprintf(&b, "          05  FILLER-%d          PIC X(%d).\n", filler, gap)
		}
		fmt.Fprintf(&b, "          05  %-18s PIC X(%d).\n", cobolName(f.Name), f.Len())
		prevEnd = f.End
	}
	return b.String()
}

// cobolName makes a name a copybook will accept: upper case, hyphens for
// anything else. The contract's rename mapping is how a column gets the name
// somebody actually wants downstream.
func cobolName(s string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(s) {
		switch {
		case r >= 'a' && r <= 'z':
			b.WriteRune(r - 32)
		case (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
		default:
			b.WriteRune('-')
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" || (out[0] >= '0' && out[0] <= '9') {
		out = "F-" + out
	}
	return out
}
