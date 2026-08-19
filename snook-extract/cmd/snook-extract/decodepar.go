package main

import (
	"fmt"
	"io"
	"os"
	"sync"

	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"

	"github.com/XogtaTech/snook-decode/config"
	"github.com/XogtaTech/snook-decode/convert"
)

// Decoding a mainframe extract on more than one core.
//
// The decode is the run. Measured on 1M records of a hundred-field copybook —
// text, display numerics and packed decimal — the whole pipeline took 20.6s of
// which tokenizing three columns with FF1 was 1.2s. The other 19.4s is decoding
// EBCDIC and encoding Parquet, and both were happening on one goroutine: the
// process averaged 1.6 cores of the twelve it had.
//
// A fixed-length record file is the easiest thing in this system to divide.
// Every record is the same width, so the boundary between one and the next is
// arithmetic — no index, no scan, no bounds query — and a range of records
// decodes without reference to any record outside it.
//
// snook-decode has had this for its own file-to-directory entry point
// (convert.RunFilesSharded) and the contract path could not reach it: that
// function opens its own output files, so it bypasses the sink, the digests,
// the spill and the manifest that a contract run is required to produce. This
// is the same idea wired through them instead.

// parallelSafe reports whether this run may be split, and says why not when it
// may not.
//
// Every condition is a case where a record cannot be decoded without knowing
// something about the records before it, so a worker starting in the middle of
// the file would be starting without it. These are the conditions
// convert.RunFilesSharded already refuses on, plus fixed framing: RDW and BDW
// can be sharded, but only after a pass that finds the record boundaries, and
// that pass reads the whole file to save reading the whole file.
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

// isGzip sniffs the magic number rather than trusting the flag.
//
// cfg.InputGzip forces gzip on; the decoder also detects it. A file that is
// gzip without anybody having said so would be split into ranges that are not
// record boundaries and are not anything else either.
func isGzip(f *os.File) bool {
	var magic [2]byte
	if _, err := f.ReadAt(magic[:], 0); err != nil {
		return false
	}
	return magic[0] == 0x1f && magic[1] == 0x8b
}

// recordWidth is the physical width of one record, from the schema.
//
// Taken from a freshly parsed copybook rather than from the tree the run
// mutates: renames, drops and filler resolution change what is written out,
// never how wide the thing on disk is. This is the same derivation
// convert.buildOffsets makes.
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

// span is a half-open byte range of the data file, aligned to record
// boundaries.
type span struct{ start, end int64 }

// recordSpans divides a file of fixed-width records into contiguous ranges.
//
// This is the whole of the correctness argument for a parallel decode, so it is
// separated from the plumbing and tested directly. The properties that matter
// are that the ranges are contiguous, disjoint, and together cover every byte:
// a gap silently drops records and an overlap silently duplicates them, and
// neither shows up as an error — only as a row count somebody has to notice.
//
// The last range runs to the end of the file rather than to the last whole
// record, so a trailing partial record is still handed to the reader. Deciding
// whether a short final record is an error belongs to the reader, which has the
// framing rules; dropping it here would be this function inventing a policy.
func recordSpans(size, recLen int64, workers int) []span {
	if recLen <= 0 || size <= 0 {
		return nil
	}
	records := size / recLen
	if records < int64(workers) {
		workers = int(records)
	}
	if workers < 1 {
		// Fewer bytes than one record, or no workers: one range over the lot,
		// which is what a serial decode would have read anyway.
		return []span{{0, size}}
	}
	spans := make([]span, 0, workers)
	for i := 0; i < workers; i++ {
		lo := int64(i) * records / int64(workers) * recLen
		hi := int64(i+1) * records / int64(workers) * recLen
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

// runDecodeParallel decodes contiguous record ranges at the same time, one part
// file per worker, and returns their stats in worker order.
//
// The outputs are opened before any worker starts, so part n holds the nth
// range of the file and the manifest's parts list is in the order the records
// were in. Doing it lazily would make the mapping depend on which goroutine got
// there first, and a rerun of the same contract would name the same rows
// differently.
func runDecodeParallel(schemaText string, dataPath string, open convert.ShardOpener,
	isCopybook bool, workers int, cfg config.Config) ([]convert.ShardStat, error) {

	root, recLen, err := recordWidth(schemaText, isCopybook, cfg)
	if err != nil {
		return nil, fmt.Errorf("cannot size a record: %w", err)
	}

	f, err := os.Open(dataPath)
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

	spans := recordSpans(size, int64(recLen), workers)

	// Opened in order, before anything runs.
	outs := make([]io.WriteCloser, len(spans))
	for i := range spans {
		w, err := open(i)
		if err != nil {
			for _, o := range outs[:i] {
				_ = o.Close()
			}
			return nil, err
		}
		outs[i] = w
	}

	stats := make([]convert.ShardStat, len(spans))
	errs := make([]error, len(spans))
	var wg sync.WaitGroup
	for i, s := range spans {
		wg.Add(1)
		go func(i int, s span) {
			defer wg.Done()
			// SectionReader reads through ReadAt, which is safe to use from
			// several goroutines against one file.
			sr := io.NewSectionReader(f, s.start, s.end-s.start)
			var n int
			var err error
			if isCopybook {
				n, err = convert.RunWithConfig(schemaText, sr, outs[i], cfg)
			} else {
				n, err = convert.RunDB2(schemaText, sr, outs[i], cfg)
			}
			stats[i] = convert.ShardStat{Rows: n}
			errs[i] = err
		}(i, s)
	}
	wg.Wait()

	// Close every output whatever happened: a part left open is a Parquet file
	// with no footer, which no reader will touch.
	for _, o := range outs {
		if cerr := o.Close(); cerr != nil && err == nil {
			err = cerr
		}
	}
	for i, e := range errs {
		if e != nil {
			return stats, fmt.Errorf("shard %d: %w", i, e)
		}
	}
	return stats, err
}
