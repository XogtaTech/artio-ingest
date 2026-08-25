// Generate a wide EBCDIC mainframe extract and the copybook that describes it.
// Both outputs use the same layout so their record boundaries cannot drift.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
)

type fieldKind int

const (
	text fieldKind = iota
	display
	packed
)

type field struct {
	name  string
	kind  fieldKind
	width int
	scale int
}

type cardRange struct {
	start int64
	count int64
}

func layout() []field {
	fields := []field{
		{name: "CUST-ID", kind: display, width: 10},
		{name: "CARD-NUMBER", kind: text, width: 16},
		{name: "SIN", kind: text, width: 9},
		{name: "PHONE", kind: text, width: 10},
	}
	for index := 1; index <= 30; index++ {
		fields = append(fields, field{name: fmt.Sprintf("TXT-%02d", index), kind: text, width: 6})
	}
	for index := 1; index <= 40; index++ {
		fields = append(fields, field{name: fmt.Sprintf("NUM-%02d", index), kind: display, width: 4})
	}
	for index := 1; index <= 26; index++ {
		fields = append(fields, field{name: fmt.Sprintf("AMT-%02d", index), kind: packed, width: 7, scale: 2})
	}
	return fields
}

func (f field) byteWidth() int {
	if f.kind == packed {
		return (f.width + 2) / 2
	}
	return f.width
}

func (f field) picture() string {
	switch f.kind {
	case text:
		return fmt.Sprintf("PIC X(%d)", f.width)
	case display:
		return fmt.Sprintf("PIC 9(%d)", f.width)
	default:
		return fmt.Sprintf("PIC S9(%d)V9(%d) COMP-3", f.width-f.scale, f.scale)
	}
}

func renderCopybook(fields []field) string {
	var output strings.Builder
	output.WriteString("       01  CUSTOMER-RECORD.\n")
	for _, field := range fields {
		output.WriteString(fmt.Sprintf("           05  %-16s %s.\n", field.name, field.picture()))
	}
	return output.String()
}

func cp037(character byte) byte {
	switch {
	case character == ' ':
		return 0x40
	case character == '-':
		return 0x60
	case character >= '0' && character <= '9':
		return 0xF0 + character - '0'
	case character >= 'A' && character <= 'I':
		return 0xC1 + character - 'A'
	case character >= 'J' && character <= 'R':
		return 0xD1 + character - 'J'
	case character >= 'S' && character <= 'Z':
		return 0xE2 + character - 'S'
	default:
		return 0x40
	}
}

func powerOfTen(digits int) int64 {
	value := int64(1)
	for index := 0; index < digits; index++ {
		value *= 10
	}
	return value
}

func writeField(buffer []byte, field field, sequence, cardNumber int64) {
	switch field.kind {
	case text:
		var value string
		switch field.name {
		case "CARD-NUMBER":
			value = fmt.Sprintf("%016d", cardNumber)
		case "SIN":
			value = fmt.Sprintf("%09d", 100000000+sequence%800000000)
		case "PHONE":
			value = fmt.Sprintf("%010d", 2125550000+sequence%9000000)
		default:
			value = fmt.Sprintf("%0*d", field.width, sequence%1000000)
		}
		if len(value) > field.width {
			value = value[:field.width]
		}
		for index := range buffer {
			if index < len(value) {
				buffer[index] = cp037(value[index])
			} else {
				buffer[index] = 0x40
			}
		}
	case display:
		value := fmt.Sprintf("%0*d", field.width, sequence%powerOfTen(field.width))
		for index := range buffer {
			buffer[index] = cp037(value[index])
		}
	case packed:
		for index := range buffer {
			buffer[index] = 0
		}
		digits := fmt.Sprintf("%0*d", field.width, sequence%powerOfTen(field.width))
		position := len(digits) - 1
		buffer[len(buffer)-1] = 0x0C
		for byteIndex := len(buffer) - 1; byteIndex >= 0 && position >= 0; byteIndex-- {
			buffer[byteIndex] |= (digits[position] - '0') << 4
			position--
			if position < 0 || byteIndex == 0 {
				break
			}
			buffer[byteIndex-1] |= digits[position] - '0'
			position--
		}
	}
}

func parseCardRanges(spec string, defaultStart, defaultCount int64) ([]cardRange, int64, error) {
	if spec == "" {
		return []cardRange{{start: defaultStart, count: defaultCount}}, defaultCount, nil
	}

	var ranges []cardRange
	var total int64
	for _, item := range strings.Split(spec, ",") {
		parts := strings.Split(item, ":")
		if len(parts) != 2 {
			return nil, 0, fmt.Errorf("invalid card range %q: want START:COUNT", item)
		}
		start, err := strconv.ParseInt(parts[0], 10, 64)
		if err != nil {
			return nil, 0, fmt.Errorf("invalid card range start %q: %w", parts[0], err)
		}
		count, err := strconv.ParseInt(parts[1], 10, 64)
		if err != nil || count < 1 {
			return nil, 0, fmt.Errorf("invalid card range count %q", parts[1])
		}
		if start < 1_000_000_000_000_000 || start+count-1 > 9_999_999_999_999_999 {
			return nil, 0, fmt.Errorf("card range %q does not fit 16 digits", item)
		}
		ranges = append(ranges, cardRange{start: start, count: count})
		total += count
	}
	return ranges, total, nil
}

func greatestCommonDivisor(left, right int64) int64 {
	for right != 0 {
		left, right = right, left%right
	}
	return left
}

func cardAt(sequence int64, ranges []cardRange, total, stride int64) int64 {
	offset := (sequence % total) * stride % total
	for _, cardRange := range ranges {
		if offset < cardRange.count {
			return cardRange.start + offset
		}
		offset -= cardRange.count
	}
	panic("unreachable card range offset")
}

func run() error {
	rowCount := flag.Int64("rows", 50_000_000, "records to write")
	cardCount := flag.Int64("cards", 1_000_000, "distinct card numbers")
	cardStart := flag.Int64("card-start", 4_111_111_111_110_000, "first card number")
	cardRanges := flag.String("card-ranges", "", "ordered START:COUNT card ranges (overrides -cards and -card-start)")
	cardStride := flag.Int64("card-stride", 1, "coprime stride that deterministically distributes card ranges")
	dataPath := flag.String("data", "wide-customers.ebcdic", "EBCDIC output path")
	copybookPath := flag.String("copybook", "wide-customers.cpy", "copybook output path")
	flag.Parse()

	if *rowCount < 1 || *cardCount < 1 {
		return fmt.Errorf("rows and cards must be positive, and cards cannot exceed rows")
	}
	ranges, distinctCards, err := parseCardRanges(*cardRanges, *cardStart, *cardCount)
	if err != nil {
		return err
	}
	if distinctCards > *rowCount {
		return fmt.Errorf("distinct cards (%d) cannot exceed rows (%d)", distinctCards, *rowCount)
	}
	if *cardStride < 1 || greatestCommonDivisor(*cardStride, distinctCards) != 1 {
		return fmt.Errorf("card stride %d must be positive and coprime with %d distinct cards", *cardStride, distinctCards)
	}

	fields := layout()
	recordWidth := 0
	for _, field := range fields {
		recordWidth += field.byteWidth()
	}
	if len(fields) != 100 || recordWidth != 489 {
		return fmt.Errorf("layout invariant failed: got %d fields and %d bytes", len(fields), recordWidth)
	}

	if err := os.WriteFile(*copybookPath, []byte(renderCopybook(fields)), 0o644); err != nil {
		return err
	}
	output, err := os.Create(*dataPath)
	if err != nil {
		return err
	}
	defer output.Close()

	writer := bufio.NewWriterSize(output, 8<<20)
	record := make([]byte, recordWidth)
	for sequence := int64(0); sequence < *rowCount; sequence++ {
		offset := 0
		cardNumber := cardAt(sequence, ranges, distinctCards, *cardStride)
		for _, field := range fields {
			width := field.byteWidth()
			writeField(record[offset:offset+width], field, sequence, cardNumber)
			offset += width
		}
		if _, err := writer.Write(record); err != nil {
			return err
		}
	}
	if err := writer.Flush(); err != nil {
		return err
	}
	fmt.Printf("wrote %d rows, %d fields, %d bytes/record, %d distinct cards\n", *rowCount, len(fields), recordWidth, distinctCards)
	return nil
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
