package main

import (
	"fmt"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/datafile"
	"io"
	"sync"

	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"

	"github.com/xogtatech/mainframeconv/config"
	"github.com/xogtatech/mainframeconv/convert"
)

// Parallel decode of fixed-length mainframe records, wired through the sink,
// digests, spill and manifest a contract run must produce. artio-decode's own
// RunFilesSharded bypasses those. See docs/design-decisions.md.

// parallelSafe reports whether this run may be split, and why not when it may
// not. Each case is one where a record cannot be decoded without knowing
// something about the records before it.
func parallelSafe(cfg config.Config, root *copybook.Node, gz bool) (string, bool) {
	switch {
	case cfg.RecordFormat != config.FormatFixed:
		return "record format is not fixed; boundaries are not arithmetic", false
	case gz || cfg.InputGzip:
		return "input is gzip, which cannot be read from an offset", false
	case cfg.RecordLengthField != "":
		return "record_length_field: a record's width is in its own bytes", false
	case copybook.HasODO(root) && cfg.VariableSizeOccurs:
		return "OCCURS DEPENDING ON: a record's width is in its own bytes", false
	case cfg.GenerateRecordId:
		return "generate_record_id: the counter is global to the run", false
	case cfg.SegmentIdLevel0 != "":
		return "segment ids: hierarchical state spans records", false
	}
	return "", true
}

// isGzip sniffs the magic number rather than trusting cfg.InputGzip: an
// undeclared gzip would be cut at offsets that are not record boundaries.
func isGzip(f io.ReaderAt) bool {
	var magic [2]byte
	if _, err := f.ReadAt(magic[:], 0); err != nil {
		return false
	}
	return magic[0] == 0x1f && magic[1] == 0x8b
}

// recordWidth is the physical width of one record, from a freshly parsed
// copybook. Renames, drops and filler resolution change what is written out,
// never how wide the thing on disk is.
func recordWidth(schemaText string, isCopybook bool, cfg config.Config) (*copybook.Node, int, error) {
	var root *copybook.Node
	var err error
	if isCopybook {
		root, err = copybook.Parse(schemaText)
	} else {
		root, err = db2.Parse(schemaText)
	}
	if err != nil {
		return nil, 0, err
	}
	if err := copybook.Layout(root); err != nil {
		return nil, 0, err
	}
	rl := cfg.RecordLength
	if rl == 0 {
		rl = root.RecordLength()
	}
	if rl <= 0 {
		return nil, 0, fmt.Errorf("record length is %d", rl)
	}
	return root, rl, nil
}

// span is a half-open byte range of the data file, record-aligned.
type span struct{ start, end int64 }

// recordSpans divides a file of fixed-width records into contiguous ranges.
//
// The whole correctness argument, so it is tested directly: ranges must be
// contiguous, disjoint and cover every byte. A gap drops records and an overlap
// duplicates them, and neither shows up as an error.
func recordSpans(size, recLen int64, workers int) []span {
	if recLen <= 0 || size <= 0 {
		return nil
	}
	records := size / recLen
	if records < int64(workers) {
		workers = int(records)
	}
	if workers < 1 {
		return []span{{0, size}}
	}
	spans := make([]span, 0, workers)
	for i := 0; i < workers; i++ {
		lo := int64(i) * records / int64(workers) * recLen
		hi := int64(i+1) * records / int64(workers) * recLen
		// The last range runs to EOF, so a trailing partial record reaches the
		// reader, which owns the framing rules and the decision.
		if i == workers-1 {
			hi = size
		}
		if lo >= hi {
			continue
		}
		spans = append(spans, span{lo, hi})
	}
	return spans
}

// rangeCount is how many pieces the file is cut into: one per worker without a
// shard target, otherwise however many of that size the file holds. Cutting by
// input size is approximate, which is why -shard-bytes says "about".
func rangeCount(size, shardBytes int64, workers int) int {
	if workers < 1 {
		workers = 1
	}
	if shardBytes <= 0 {
		return workers
	}
	n := int((size + shardBytes - 1) / shardBytes)
	// Never fewer pieces than workers: an oversized target must not quietly
	// turn off the parallelism.
	if n < workers {
		return workers
	}
	return n
}

// runDecodeParallel decodes contiguous record ranges, at most `workers` at a
// time, and returns their stats in range order. A range's number is its part
// number, so the parts list runs from the file's first row to its last.
func runDecodeParallel(schemaText string, dataPath string, open convert.ShardOpener,
	isCopybook bool, workers int, shardBytes int64, cfg config.Config) ([]convert.ShardStat, error) {

	root, recLen, err := recordWidth(schemaText, isCopybook, cfg)
	if err != nil {
		return nil, fmt.Errorf("cannot size a record: %w", err)
	}

	f, err := datafile.Open(dataPath) // #nosec G304 -- dataPath is the -data flag of unload or premint, passed through decodeTo; opened read-only
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	size := fi.Size()

	if why, ok := parallelSafe(cfg, root, isGzip(f)); !ok {
		return nil, fmt.Errorf("this extract cannot be split: %s", why)
	}

	spans := recordSpans(size, int64(recLen), rangeCount(size, shardBytes, workers))
	stats := make([]convert.ShardStat, len(spans))
	errs := make([]error, len(spans))

	// A queue rather than a goroutine each: with a shard target there can be
	// hundreds of ranges, and one open Parquet writer apiece is the memory this
	// exists to bound.
	next := make(chan int)
	go func() {
		defer close(next)
		for i := range spans {
			next <- i
		}
	}()

	pool := workers
	if pool > len(spans) {
		pool = len(spans)
	}
	var wg sync.WaitGroup
	for w := 0; w < pool; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range next {
				stats[i], errs[i] = decodeRange(f, spans[i], i, schemaText, isCopybook, open, cfg)
			}
		}()
	}
	wg.Wait()

	for i, e := range errs {
		if e != nil {
			return stats, fmt.Errorf("shard %d: %w", i, e)
		}
	}
	return stats, nil
}

// decodeRange decodes one range into its own part file, closing the output on
// both paths: a part left open is a Parquet file with no footer.
func decodeRange(f io.ReaderAt, s span, n int, schemaText string, isCopybook bool,
	open convert.ShardOpener, cfg config.Config) (convert.ShardStat, error) {

	out, err := open(n)
	if err != nil {
		return convert.ShardStat{}, err
	}
	// SectionReader reads through ReadAt, safe from several goroutines.
	sr := io.NewSectionReader(f, s.start, s.end-s.start)
	var rows int
	if isCopybook {
		rows, err = convert.RunWithConfig(schemaText, sr, out, cfg)
	} else {
		rows, err = convert.RunDB2(schemaText, sr, out, cfg)
	}
	if cerr := out.Close(); cerr != nil && err == nil {
		err = cerr
	}
	return convert.ShardStat{Rows: rows}, err
}
