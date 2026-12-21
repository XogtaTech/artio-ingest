package main

import (
	"encoding/binary"
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/datafile"

	"github.com/xogtatech/mainframeconv/config"
)

// Framing sniffed from the head of the file, used only to contradict a
// declared -record-format. A wrong framing does not fail on its own: a blocked
// file read as rdw returns one row per block and exit 0.
type framing int

const (
	framingUnknown framing = iota
	framingRDW
	framingBDW
)

func (f framing) String() string {
	switch f {
	case framingRDW:
		return "rdw"
	case framingBDW:
		return "bdw"
	}
	return "unknown"
}

// How much of the head to sniff, and how many descriptors are enough. Every
// descriptor must be followed by two zero bytes and land exactly on the next
// one, so a handful in a row is already past coincidence.
const (
	sniffBytes  = 1 << 16
	sniffFrames = 32
	minFrames   = 3
)

// tiles walks length-prefixed frames from the start of data. It returns the
// spans that fit whole inside it, and whether every one of them landed exactly
// on the next — a frame running past the end is the prefix ending, not a
// failure, so it stops rather than refusing.
func tiles(data []byte, limit int) ([][]byte, bool) {
	var out [][]byte
	pos := 0
	for len(out) < limit {
		if pos+4 > len(data) {
			return out, true
		}
		// The two bytes after the length are reserved and zero. This is what
		// keeps text records from being read as descriptors.
		if data[pos+2] != 0 || data[pos+3] != 0 {
			return out, false
		}
		n := int(binary.BigEndian.Uint16(data[pos : pos+2]))
		if n <= 4 {
			return out, false
		}
		if pos+n > len(data) {
			return out, true
		}
		out = append(out, data[pos+4:pos+n])
		pos += n
	}
	return out, true
}

// sniffFraming reports what the head of the file looks like. Both V and VB
// tile at the outer level; what separates them is that a VB block's payload
// tiles again into records, which a V record's payload does not.
func sniffFraming(data []byte) framing {
	blocks, ok := tiles(data, sniffFrames)
	if !ok || len(blocks) < minFrames {
		return framingUnknown
	}
	for _, b := range blocks {
		inner, ok := tiles(b, sniffFrames)
		if !ok || len(inner) == 0 {
			return framingRDW
		}
		// A block is filled by its records exactly; a leftover tail means the
		// outer frame was a record, not a block.
		if consumed(inner) != len(b) {
			return framingRDW
		}
	}
	return framingBDW
}

func consumed(frames [][]byte) int {
	n := 0
	for _, f := range frames {
		n += len(f) + 4
	}
	return n
}

// checkFraming refuses a -record-format the file itself contradicts. Only a
// confident reading contradicts anything: framingUnknown passes, so a file this
// cannot read stays the operator's call.
func checkFraming(path string, cfg config.Config, gz bool) error {
	if gz || cfg.InputGzip {
		return nil // Cannot be read from the head without inflating it.
	}
	f, err := datafile.Open(path) // #nosec G304 -- path is the -data flag of unload or premint; opened read-only to check the record framing before decode
	if err != nil {
		return nil // The decoder will report this properly.
	}
	defer f.Close()

	buf := make([]byte, sniffBytes)
	n, _ := f.Read(buf)
	if n < 8 {
		return nil
	}
	got := sniffFraming(buf[:n])
	if got == framingUnknown {
		return nil
	}

	var declared string
	switch cfg.RecordFormat {
	case config.FormatRDW:
		declared = "rdw"
	case config.FormatBDW:
		declared = "bdw"
	case config.FormatFixed:
		declared = "fixed"
	default:
		return nil
	}
	if declared == got.String() {
		return nil
	}
	return fmt.Errorf(
		"-record-format is %s but %s is framed %s. Reading it as %s does not "+
			"fail — it returns a plausible row count built from the wrong "+
			"boundaries. Pass -record-format %s, or -skip-framing-check if this "+
			"reading is wrong",
		declared, path, got, declared, got)
}
