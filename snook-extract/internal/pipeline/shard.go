package pipeline

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"hash"
	"io"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/compress"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// ShardBytes is the target size of one output file.
//
// 128MB because that is the size the object stores, the query engines and the
// readers all behave well at: big enough that per-object overhead disappears,
// small enough to parallelise a scan and to retry a failed upload without
// resending an hour of work.
const ShardBytes int64 = 128 << 20

// Sink creates the shards. A filesystem and an object store differ only here.
type Sink interface {
	// Create opens shard n for writing. Name is for the manifest.
	Create(n int) (w io.WriteCloser, name string, err error)
}

// Shard is one written file, as the manifest records it.
type Shard struct {
	Name   string
	Bytes  int64
	SHA256 string
	Rows   int64
}

// ShardedWriter writes record batches as a sequence of bounded files, closing
// and handing on each one as it fills.
//
// This is what lets an extract be larger than memory *and* larger than the
// local disk: with an object-store sink each shard leaves as it completes, so
// nothing accumulates. It also removes the second write — the extract used to
// produce one local file which snook-load then read whole (all of it, into
// memory) and wrote again at the destination.
//
// Rolling happens between batches, never inside one: a Parquet file has a
// footer, and a row group split across two files is two corrupt files.
type ShardedWriter struct {
	sink   Sink
	schema *arrow.Schema
	limit  int64

	cur    io.WriteCloser
	fw     *pqarrow.FileWriter
	count  *countingWriter
	digest hash.Hash
	name   string
	rows   int64
	n      int

	shards []Shard
}

// NewShardedWriter writes to sink, rolling at limit bytes (0 means ShardBytes).
func NewShardedWriter(sink Sink, schema *arrow.Schema, limit int64) *ShardedWriter {
	if limit <= 0 {
		limit = ShardBytes
	}
	return &ShardedWriter{sink: sink, schema: schema, limit: limit}
}

// countingWriter measures and digests on the way past, so neither costs a
// second pass over the bytes — which for an object-store shard would mean
// downloading what we just uploaded.
type countingWriter struct {
	w io.Writer
	h hash.Hash
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	if n > 0 {
		c.h.Write(p[:n])
	}
	return n, err
}

func (s *ShardedWriter) Write(rec arrow.Record) error {
	if rec.NumRows() == 0 {
		return nil
	}
	if s.fw == nil {
		if err := s.open(); err != nil {
			return err
		}
	}
	if err := s.fw.Write(rec); err != nil {
		return err
	}
	s.rows += rec.NumRows()

	// Checked after the write and between batches. Parquet buffers a row group
	// before flushing, so the count lags the true size — the shards come out
	// near the limit rather than exactly at it, which is what the limit is for.
	if s.count.n >= s.limit {
		return s.roll()
	}
	return nil
}

func (s *ShardedWriter) open() error {
	w, name, err := s.sink.Create(s.n)
	if err != nil {
		return err
	}
	s.cur, s.name = w, name
	s.digest = sha256.New()
	s.count = &countingWriter{w: w, h: s.digest}
	props := parquet.NewWriterProperties(parquet.WithCompression(compress.Codecs.Snappy))
	fw, err := pqarrow.NewFileWriter(s.schema, s.count, props, pqarrow.DefaultWriterProps())
	if err != nil {
		w.Close()
		return fmt.Errorf("parquet writer: %w", err)
	}
	s.fw = fw
	s.rows = 0
	return nil
}

// roll finishes the current shard and readies the next.
func (s *ShardedWriter) roll() error {
	if s.fw == nil {
		return nil
	}
	if err := s.fw.Close(); err != nil {
		s.cur.Close()
		s.fw = nil
		return err
	}
	// The Parquet writer does not own this sink, so the shard is closed here —
	// and for an object store that close is the upload completing, which is why
	// its error matters as much as the write's.
	if err := s.cur.Close(); err != nil {
		s.fw = nil
		return fmt.Errorf("close shard %s: %w", s.name, err)
	}
	s.shards = append(s.shards, Shard{
		Name: s.name, Bytes: s.count.n, Rows: s.rows,
		SHA256: "sha256:" + hex.EncodeToString(s.digest.Sum(nil)),
	})
	s.fw, s.cur = nil, nil
	s.n++
	return nil
}

// Close finishes the last shard.
func (s *ShardedWriter) Close() error { return s.roll() }

// Shards are the files written, in order.
func (s *ShardedWriter) Shards() []Shard { return s.shards }
