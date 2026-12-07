// Package convert wires the copybook parser, record reader, decoders and
// Parquet writer into a single pipeline.
package convert

import (
	"bufio"
	"compress/gzip"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/xogtatech/gomainframe/copybook"
	"github.com/xogtatech/gomainframe/db2"
	"github.com/xogtatech/gomainframe/encoding"
	"github.com/xogtatech/gomainframe/lenfield"
	"github.com/xogtatech/gomainframe/reader"

	"github.com/xogtatech/artio-ingest/artio-decode/config"
	"github.com/xogtatech/artio-ingest/artio-decode/parquetw"
)

// createOutput creates (or truncates) an output file with 0640 permissions:
// owner read/write, group read, no access for "other". Converted extracts can
// contain sensitive data and must never be world-readable. We chmod as well as
// pass the create mode, so a path that already existed with looser permissions
// is tightened rather than left as-is (O_TRUNC does not change existing perms).
func createOutput(path string) (*os.File, error) {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o640)
	if err != nil {
		return nil, err
	}
	if err := f.Chmod(0o640); err != nil {
		_ = f.Close()
		return nil, err
	}
	return f, nil
}

// Options configures a conversion run.
type Options struct {
	CodePage     string // cp037 | cp500 | cp1047 | cp1140
	RecordFormat string // fixed | rdw | bdw
	RecordLength int    // fixed only; 0 => derive from the copybook
	Compression  string // snappy | zstd | gzip | none
	TrimRight    bool   // trim trailing spaces/NULs on text fields
	BatchSize    int    // rows per Arrow record batch
}

// Default returns sensible defaults (North American EBCDIC, fixed records,
// snappy compression).
func Default() Options {
	return Options{
		CodePage:     "cp037",
		RecordFormat: "fixed",
		Compression:  "snappy",
		TrimRight:    true,
		BatchSize:    8192,
	}
}

// RunWithConfig converts using the full option-map configuration.
func RunWithConfig(copybookText string, in io.Reader, out io.Writer, cfg config.Config) (int, error) {
	if err := cfg.RequireImplemented(); err != nil {
		return 0, err
	}
	root, err := copybook.Parse(copybookText)
	if err != nil {
		return 0, err
	}
	if err := copybook.Layout(root); err != nil {
		return 0, err
	}
	return runWithRoot(root, in, out, cfg)
}

// ShardOpener opens the nth output of a sharded run. n counts from zero, and
// the opener is called for the first shard whether or not a second follows — a
// run that fits in one shard must produce the same single output as an
// unsharded one.
type ShardOpener func(n int) (io.WriteCloser, error)

// ShardStat is what one shard turned out to be. The caller needs both numbers
// to describe the run: a manifest recording only a total cannot say which
// object holds which rows.
type ShardStat struct {
	Rows  int
	Bytes int64
}

// RunShardedWithConfig converts a copybook-described stream into one or more
// Parquet outputs, rolling to the next when the current one reaches target
// bytes. A target of zero writes a single output.
//
// Taking an opener rather than a writer is the point of the signature: rolling
// means closing an output, and a caller writing to an object store needs that
// close to be the upload — so it has to own creation.
//
// Sharding is a memory decision before it is a file-size one. The writer holds
// a finished row group plus the batch being assembled, and on a large extract
// with protected columns — where every value is also passing through
// tokenization — that is the difference between a job that fits on the source
// system and one that does not.
func RunShardedWithConfig(copybookText string, in io.Reader, open ShardOpener,
	target int64, cfg config.Config) ([]ShardStat, error) {
	if err := cfg.RequireImplemented(); err != nil {
		return nil, err
	}
	root, err := copybook.Parse(copybookText)
	if err != nil {
		return nil, err
	}
	if err := copybook.Layout(root); err != nil {
		return nil, err
	}
	return runWithRootSharded(root, in, open, target, cfg)
}

// RunDB2Sharded is RunShardedWithConfig for a DB2 LOAD control card. It keeps
// RunDB2's hexadecimal-floating-point default, so the two schema sources never
// decode the same FLOAT column differently.
func RunDB2Sharded(loadcard string, in io.Reader, open ShardOpener,
	target int64, cfg config.Config) ([]ShardStat, error) {
	if err := cfg.RequireImplemented(); err != nil {
		return nil, err
	}
	root, err := db2.Parse(loadcard)
	if err != nil {
		return nil, err
	}
	if !cfg.FloatingPointIBM {
		cfg.FloatingPointIBM = true // DB2 z/OS FLOAT is HFP
	}
	return runWithRootSharded(root, in, open, target, cfg)
}

// nopWriteCloser adapts the single-output path onto the sharded one. Close is a
// no-op because the caller of runWithRoot owns the writer it passed in and
// closes it itself; closing here would finalize an output twice.
type nopWriteCloser struct{ io.Writer }

func (nopWriteCloser) Close() error { return nil }

// runWithRoot drives the reader→writer pipeline for an already-laid-out schema
// root — from a copybook (copybook.Parse+Layout) or a DB2 LOAD card (db2.Parse).
//
// One shard, expressed as the sharded run with no target, so there is a single
// record loop rather than two that have to be kept in agreement.
func runWithRoot(root *copybook.Node, in io.Reader, out io.Writer, cfg config.Config) (int, error) {
	stats, err := runWithRootSharded(root, in,
		func(int) (io.WriteCloser, error) { return nopWriteCloser{out}, nil }, 0, cfg)
	rows := 0
	for _, s := range stats {
		rows += s.Rows
	}
	return rows, err
}

func runWithRootSharded(root *copybook.Node, in io.Reader, open ShardOpener,
	target int64, cfg config.Config) ([]ShardStat, error) {
	copybook.ResolveFillers(root, cfg.DropGroupFillers, cfg.DropValueFillers)
	applyRename(root, cfg.Rename)
	applyDrop(root, cfg.Drop)
	if cfg.NestChildren {
		if cfg.SegmentIdLevel0 == "" {
			return nil, fmt.Errorf("convert: nest_children requires segment_id_level0 (the root marker)")
		}
		if cfg.SchemaKeepOriginal || cfg.Debug != "" || len(cfg.NonTerminals) > 0 {
			return nil, fmt.Errorf("convert: nest_children can't be combined with keep_original, debug or non_terminals")
		}
		// A nested record can span a flush, so a shard boundary could cut a
		// parent from its children. Refused rather than rolled, the same way
		// RunFilesParted refuses it.
		if target > 0 {
			return nil, fmt.Errorf("convert: nest_children can't be combined with sharding")
		}
	}

	rcfg, err := readerConfig(cfg, root)
	if err != nil {
		return nil, err
	}
	dec, mixed, err := encoding.BuildDecoders(codePageFor(cfg), trimPolicy(cfg.StringTrimming))
	if err != nil {
		return nil, err
	}
	codec, err := parseCodec(cfg.Compression)
	if err != nil {
		return nil, err
	}
	if cfg.RecordLengthField != "" {
		prefix, resolver, err := lenfield.Build(root, cfg.RecordLengthField, cfg.RecordLengthMap, dec)
		if err != nil {
			return nil, err
		}
		rcfg.LengthPrefixSize = prefix
		rcfg.LengthResolver = resolver
	}
	in, err = wrapGzip(in, cfg.InputGzip)
	if err != nil {
		return nil, err
	}

	// The column-at-a-time path, for flat fixed-width layouts. See fast.go.
	fast := newFastPath(root, rcfg, dec, mixed, cfg)

	var (
		stats     []ShardStat
		w         recordWriter
		flat      *parquetw.FlatWriter
		sink      io.WriteCloser
		shardRows int
	)
	// openShard starts the next output. Both handles are replaced together;
	// anything that leaves one live and the other closed leaks a file handle or
	// finalizes an output nobody is writing to.
	openShard := func() error {
		s, err := open(len(stats))
		if err != nil {
			return err
		}
		if fast != nil {
			fwr, err := parquetw.NewFlatWriter(s, root, dec, codec, cfg.BatchSize, behaviourFor(cfg))
			if err != nil {
				_ = s.Close()
				return err
			}
			sink, w, flat, shardRows = s, fwr, fwr, 0
			return nil
		}
		nw, err := parquetw.NewWriter(s, root, dec, codec, cfg.BatchSize, behaviourFor(cfg))
		if err != nil {
			_ = s.Close()
			return err
		}
		nw.SetDBCS(mixed)
		sink, w, shardRows = s, nw, 0
		return nil
	}
	// closeShard finalizes the current output and records what it turned out to
	// be. The Parquet close writes the footer, so the byte count is only true
	// afterwards.
	closeShard := func() error {
		if w == nil {
			return nil
		}
		if err := w.Close(); err != nil {
			_ = sink.Close()
			return err
		}
		bytes := w.BytesWritten()
		if err := sink.Close(); err != nil {
			return err
		}
		stats = append(stats, ShardStat{Rows: shardRows, Bytes: bytes})
		w, flat, sink = nil, nil, nil
		return nil
	}
	abandon := func() {
		if w != nil {
			_ = w.Close()
		}
		if sink != nil {
			_ = sink.Close()
		}
	}
	if err := openShard(); err != nil {
		return nil, err
	}

	skip := strings.EqualFold(cfg.OnRecordError, "skip")
	count, skipped := 0, 0
	// prevBytes and lastDelta track how much a row group costs, so the cut
	// happens before one more would overshoot the target rather than after.
	var prevBytes, lastDelta int64
	// maybeRoll cuts to the next output when the current one is big enough. It
	// is called after every record on the record path and after every block on
	// the column path.
	maybeRoll := func() error {
		if target <= 0 {
			return nil
		}
		// BytesWritten counts finalized row groups only, so this can only roll
		// on a row-group boundary — which is exactly where a Parquet file may
		// be cut.
		if b := w.BytesWritten(); b > 0 {
			if b > prevBytes {
				lastDelta = b - prevBytes
				prevBytes = b
			}
			if b+lastDelta >= target {
				if err := closeShard(); err != nil {
					return err
				}
				if err := openShard(); err != nil {
					return err
				}
				prevBytes, lastDelta = 0, 0
			}
		}
		return nil
	}

	if fast != nil {
		rest, fail, err := fast.run(in, func() *parquetw.FlatWriter { return flat }, func(rec []byte) error {
			if err := w.WriteRecord(rec); err != nil {
				if skip {
					skipped++
					return nil
				}
				abandon()
				return fmt.Errorf("writing record %d: %w", count+1, err)
			}
			count++
			shardRows++
			return nil
		}, func(rows int) error {
			count += rows
			shardRows += rows
			return maybeRoll()
		})
		switch fail {
		case failRead:
			abandon()
			return stats, fmt.Errorf("reading record %d: %w", count+1, err)
		case failWrite:
			abandon()
			return stats, fmt.Errorf("writing record %d: %w", count+1, err)
		case failDone:
			return stats, err
		case failNone:
			// Only a partial final record is left, and the record reader owns
			// the verdict on it. It must not be sniffed for gzip: the stream's
			// head was, and this is not the head.
			rcfg.NoDecompress = true
		}
		in = rest
	}

	rr := reader.NewWithConfig(in, rcfg)
	for {
		rec, err := rr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			abandon()
			return stats, fmt.Errorf("reading record %d: %w", count+1, err)
		}
		if err := w.WriteRecord(rec); err != nil {
			if skip {
				skipped++
				continue
			}
			abandon()
			return stats, fmt.Errorf("writing record %d: %w", count+1, err)
		}
		count++
		shardRows++

		if err := maybeRoll(); err != nil {
			return stats, err
		}
	}
	if skipped > 0 {
		fmt.Fprintf(os.Stderr, "warning: skipped %d unparseable record(s)\n", skipped)
	}
	if err := closeShard(); err != nil {
		return stats, err
	}
	return stats, nil
}

// RunDB2 converts a DB2 (z/OS) UNLOAD stream described by a LOAD control card —
// the copybook-free schema source. DB2 z/OS FLOAT columns are hexadecimal
// floating point, so HFP is enabled by default (override via
// floating_point_format). The unload is fixed-length by default.
func RunDB2(loadcard string, in io.Reader, out io.Writer, cfg config.Config) (int, error) {
	if err := cfg.RequireImplemented(); err != nil {
		return 0, err
	}
	root, err := db2.Parse(loadcard)
	if err != nil {
		return 0, err
	}
	if !cfg.FloatingPointIBM {
		cfg.FloatingPointIBM = true // DB2 z/OS FLOAT is HFP
	}
	return runWithRoot(root, in, out, cfg)
}

// RunDB2Files is the on-disk wrapper for RunDB2.
func RunDB2Files(loadcardPath, dataPath, outPath string, cfg config.Config) (int, error) {
	card, err := os.ReadFile(loadcardPath)
	if err != nil {
		return 0, err
	}
	in, err := os.Open(dataPath)
	if err != nil {
		return 0, err
	}
	defer in.Close()
	src, err := wrapGzip(in, cfg.InputGzip)
	if err != nil {
		return 0, err
	}
	out, err := createOutput(outPath)
	if err != nil {
		return 0, err
	}
	n, err := RunDB2(string(card), src, out, cfg)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return n, err
}

// wrapGzip returns a gunzipping reader if the stream begins with the gzip magic
// bytes (or force is set), else the original reader.
func wrapGzip(r io.Reader, force bool) (io.Reader, error) {
	br := bufio.NewReader(r)
	if !force {
		magic, err := br.Peek(2)
		if err != nil || magic[0] != 0x1f || magic[1] != 0x8b {
			return br, nil
		}
	}
	return gzip.NewReader(br)
}

// RunFilesWithConfig is the on-disk wrapper for RunWithConfig. It also honors
// file_start_offset / file_end_offset by windowing the input file.
func RunFilesWithConfig(copybookPath, dataPath, outPath string, cfg config.Config) (int, error) {
	cb := cfg.CopybookContents
	if cb == "" {
		b, err := os.ReadFile(copybookPath)
		if err != nil {
			return 0, err
		}
		cb = string(b)
	}
	f, err := os.Open(dataPath)
	if err != nil {
		return 0, err
	}
	defer f.Close()

	var in io.Reader = f
	if cfg.FileStartOffset > 0 || cfg.FileEndOffset > 0 {
		fi, err := f.Stat()
		if err != nil {
			return 0, err
		}
		start := int64(cfg.FileStartOffset)
		end := fi.Size() - int64(cfg.FileEndOffset)
		if start < 0 || end < start || end > fi.Size() {
			return 0, fmt.Errorf("convert: file offsets [%d,%d] invalid for %d-byte file", cfg.FileStartOffset, cfg.FileEndOffset, fi.Size())
		}
		in = io.NewSectionReader(f, start, end-start)
	}

	out, err := createOutput(outPath)
	if err != nil {
		return 0, err
	}
	n, err := RunWithConfig(cb, in, out, cfg)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return n, err
}

func readerConfig(cfg config.Config, root *copybook.Node) (reader.Config, error) {
	var format reader.Format
	switch cfg.RecordFormat {
	case config.FormatFixed:
		format = reader.Fixed
	case config.FormatRDW:
		format = reader.VariableRDW
	case config.FormatBDW:
		format = reader.VariableBlockedBDW
	case config.FormatASCIIText:
		format = reader.ASCIIText
	default:
		return reader.Config{}, fmt.Errorf("convert: unsupported record format")
	}
	recLen := cfg.RecordLength
	if format == reader.Fixed && recLen == 0 {
		recLen = root.RecordLength()
	}
	return reader.Config{
		Format:                format,
		RecordLength:          recLen,
		RDWBigEndian:          cfg.IsRDWBigEndian,
		BDWBigEndian:          cfg.IsBDWBigEndian,
		RDWAdjustment:         cfg.RDWAdjustment,
		BDWAdjustment:         cfg.BDWAdjustment,
		RDWPartOfRecordLength: cfg.IsRDWPartOfRecordLength,
		RecordStartOffset:     cfg.RecordStartOffset,
		RecordEndOffset:       cfg.RecordEndOffset,
		MinRecordLength:       cfg.MinimumRecordLength,
		MaxRecordLength:       cfg.MaximumRecordLength,
	}, nil
}

func trimPolicy(t config.TrimPolicy) encoding.TrimPolicy {
	switch t {
	case config.TrimNone:
		return encoding.TrimNone
	case config.TrimLeft:
		return encoding.TrimLeft
	case config.TrimRight:
		return encoding.TrimRight
	case config.TrimKeepAll:
		return encoding.TrimKeepAll
	default:
		return encoding.TrimBoth
	}
}

// Run converts an EBCDIC stream to Parquet and returns the record count.
func Run(copybookText string, in io.Reader, out io.Writer, opt Options) (int, error) {
	root, err := copybook.Parse(copybookText)
	if err != nil {
		return 0, err
	}
	if err := copybook.Layout(root); err != nil {
		return 0, err
	}

	format, err := parseFormat(opt.RecordFormat)
	if err != nil {
		return 0, err
	}
	recLen := opt.RecordLength
	if format == reader.Fixed && recLen == 0 {
		recLen = root.RecordLength()
	}

	policy := encoding.TrimNone
	if opt.TrimRight {
		policy = encoding.TrimRight
	}
	dec, mixed, err := encoding.BuildDecoders(opt.CodePage, policy)
	if err != nil {
		return 0, err
	}
	codec, err := parseCodec(opt.Compression)
	if err != nil {
		return 0, err
	}

	w, err := parquetw.NewWriter(out, root, dec, codec, opt.BatchSize, parquetw.Behaviour{})
	if err != nil {
		return 0, err
	}
	w.SetDBCS(mixed)

	rr := reader.New(in, format, recLen)
	count := 0
	for {
		rec, err := rr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			_ = w.Close()
			return count, fmt.Errorf("reading record %d: %w", count+1, err)
		}
		if err := w.WriteRecord(rec); err != nil {
			_ = w.Close()
			return count, fmt.Errorf("writing record %d: %w", count+1, err)
		}
		count++
	}
	if err := w.Close(); err != nil {
		return count, err
	}
	return count, nil
}

// RunFiles is a convenience wrapper around Run for on-disk paths.
func RunFiles(copybookPath, dataPath, outPath string, opt Options) (int, error) {
	cb, err := os.ReadFile(copybookPath)
	if err != nil {
		return 0, err
	}
	in, err := os.Open(dataPath)
	if err != nil {
		return 0, err
	}
	defer in.Close()

	out, err := createOutput(outPath)
	if err != nil {
		return 0, err
	}
	defer out.Close()

	return Run(string(cb), in, out, opt)
}

// DeriveRecordLength parses the copybook and returns its fixed record length.
func DeriveRecordLength(copybookText string) (int, error) {
	root, err := copybook.Parse(copybookText)
	if err != nil {
		return 0, err
	}
	if err := copybook.Layout(root); err != nil {
		return 0, err
	}
	return root.RecordLength(), nil
}

func parseFormat(s string) (reader.Format, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "fixed", "fb", "f":
		return reader.Fixed, nil
	case "rdw", "v", "variable":
		return reader.VariableRDW, nil
	case "bdw", "vb":
		return reader.VariableBlockedBDW, nil
	default:
		return 0, fmt.Errorf("convert: unknown record format %q", s)
	}
}

func parseCodec(s string) (compress.Compression, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "", "snappy":
		return compress.Codecs.Snappy, nil
	case "zstd":
		return compress.Codecs.Zstd, nil
	case "gzip":
		return compress.Codecs.Gzip, nil
	case "none", "uncompressed":
		return compress.Codecs.Uncompressed, nil
	default:
		return compress.Codecs.Snappy, fmt.Errorf("convert: unknown compression %q", s)
	}
}

// applyRename rewrites leaf column names in the schema tree.
//
// It runs here, on the tree, rather than on the emitted Arrow schema, because
// the writer derives two things from these nodes: the Parquet field names and
// the keys it looks decoders up by. Renaming the schema alone would leave those
// two disagreeing, and the symptom would be empty columns rather than an error.
//
// Matching is on the sanitised name — what the column will actually be called —
// so the caller writes the alias against the name it sees, not the raw COBOL.
func applyRename(root *copybook.Node, rename map[string]string) {
	if len(rename) == 0 {
		return
	}
	var walk func(n *copybook.Node)
	walk = func(n *copybook.Node) {
		if len(n.Children) == 0 {
			if n.Drop || n.Name == "" {
				return
			}
			if target, ok := rename[parquetw.Sanitize(n.Name)]; ok {
				n.Name = target
			}
			return
		}
		for _, c := range n.Children {
			walk(c)
		}
	}
	walk(root)
}

// applyDrop marks leaf columns to be left out of the output.
//
// It sets the same Drop flag the copybook parser uses for FILLER, so a skipped
// column is absent from the schema and from every row rather than written and
// then ignored — nothing downstream has to know it was ever there.
//
// Runs after applyRename so both are matched against the source name, which is
// the name the author is reading when they decide either.
func applyDrop(root *copybook.Node, drop []string) {
	if len(drop) == 0 {
		return
	}
	wanted := make(map[string]bool, len(drop))
	for _, name := range drop {
		wanted[name] = true
	}
	var walk func(n *copybook.Node)
	walk = func(n *copybook.Node) {
		if len(n.Children) == 0 {
			if n.Name != "" && wanted[parquetw.Sanitize(n.Name)] {
				n.Drop = true
			}
			return
		}
		for _, c := range n.Children {
			walk(c)
		}
	}
	walk(root)
}

// addedFor maps the config's constant columns onto the writer's shape.
func addedFor(cfg config.Config) []parquetw.AddedColumn {
	if len(cfg.AddColumns) == 0 {
		return nil
	}
	out := make([]parquetw.AddedColumn, 0, len(cfg.AddColumns))
	for _, c := range cfg.AddColumns {
		out = append(out, parquetw.AddedColumn{Name: c.Name, Type: c.Type, Value: c.Value})
	}
	return out
}
