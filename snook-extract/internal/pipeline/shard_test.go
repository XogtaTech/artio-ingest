package pipeline

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
)

func batch(t *testing.T, schema *arrow.Schema, rows int, fill string) arrow.Record {
	t.Helper()
	b := array.NewRecordBuilder(memory.NewGoAllocator(), schema)
	defer b.Release()
	for i := 0; i < rows; i++ {
		b.Field(0).(*array.StringBuilder).Append(fill)
	}
	return b.NewRecord()
}

func shardSchema() *arrow.Schema {
	return arrow.NewSchema([]arrow.Field{
		{Name: "payload", Type: arrow.BinaryTypes.String, Nullable: true}}, nil)
}

// The point of sharding: an extract larger than memory, and larger than the
// local disk when the shards leave as they are written.
func TestItRollsToANewShardAtTheLimit(t *testing.T) {
	dir := t.TempDir()
	schema := shardSchema()
	sink, err := NewSink(dir, "claims")
	if err != nil {
		t.Fatal(err)
	}
	// A small limit so the test is a test rather than a benchmark.
	w := NewShardedWriter(sink, schema, 4096)

	for i := 0; i < 40; i++ {
		rec := batch(t, schema, 200, strings.Repeat("x", 64))
		if err := w.Write(rec); err != nil {
			t.Fatal(err)
		}
		rec.Release()
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	shards := w.Shards()
	if len(shards) < 2 {
		t.Fatalf("wrote %d shard(s); the limit should have rolled several", len(shards))
	}

	var rows int64
	for _, s := range shards {
		rows += s.Rows
		// Every shard has to be a whole Parquet file. A row group split across
		// two files is two corrupt files, so this is the assertion that matters.
		f, err := os.Open(s.Name)
		if err != nil {
			t.Fatal(err)
		}
		pf, err := file.NewParquetReader(f)
		if err != nil {
			t.Fatalf("shard %s is not readable Parquet: %v", filepath.Base(s.Name), err)
		}
		if pf.NumRows() != s.Rows {
			t.Errorf("shard %s: footer says %d rows, manifest says %d",
				filepath.Base(s.Name), pf.NumRows(), s.Rows)
		}
		pf.Close()
		f.Close()
	}
	if rows != 40*200 {
		t.Errorf("rows across shards = %d, want %d", rows, 40*200)
	}
}

// The digest is taken on the way past, because computing it afterwards would
// mean reading back what was just written — and for an object-store shard that
// is downloading what was just uploaded.
func TestDigestsAreTakenInFlightAndAreCorrect(t *testing.T) {
	dir := t.TempDir()
	schema := shardSchema()
	sink, err := NewSink(dir, "claims")
	if err != nil {
		t.Fatal(err)
	}
	w := NewShardedWriter(sink, schema, 0) // one shard: nothing rolls

	rec := batch(t, schema, 10, "hello")
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	rec.Release()
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	shards := w.Shards()
	if len(shards) != 1 {
		t.Fatalf("want 1 shard, got %d", len(shards))
	}
	raw, err := os.ReadFile(shards[0].Name)
	if err != nil {
		t.Fatal(err)
	}
	sum := "sha256:" + hex.EncodeToString(func() []byte {
		h := sha256.New()
		h.Write(raw)
		return h.Sum(nil)
	}())
	if shards[0].SHA256 != sum {
		t.Errorf("in-flight digest %s does not match the file %s",
			shards[0].SHA256, sum)
	}
	if shards[0].Bytes != int64(len(raw)) {
		t.Errorf("byte count %d, file is %d", shards[0].Bytes, len(raw))
	}
}

func TestNoRowsWritesNoShard(t *testing.T) {
	dir := t.TempDir()
	w := NewShardedWriter(mustSink(t, dir, "empty"), shardSchema(), 0)
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	if len(w.Shards()) != 0 {
		t.Fatalf("an empty extract created %d shard(s)", len(w.Shards()))
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 0 {
		t.Errorf("an empty extract left %d file(s) behind", len(entries))
	}
}

// The first shard keeps the plain name so a single-shard extract — which is
// most of them — looks exactly as it did before.
func TestTheFirstShardKeepsThePlainName(t *testing.T) {
	if got := shardName("claims", 0); got != "claims.parquet" {
		t.Errorf("first shard is %q", got)
	}
	if got := shardName("claims", 1); got != "claims-00001.parquet" {
		t.Errorf("second shard is %q", got)
	}
}

func TestRemotePrefixesAreRecognised(t *testing.T) {
	for prefix, want := range map[string]bool{
		"/landed":                   false,
		"file:///landed":            false,
		"s3://bucket/landed":        true,
		"gs://bucket/landed":        true,
		"azblob://container/landed": true,
	} {
		if got := remote(prefix); got != want {
			t.Errorf("remote(%q) = %v, want %v", prefix, got, want)
		}
	}
}

func mustSink(t *testing.T, dir, base string) Sink {
	t.Helper()
	s, err := NewSink(dir, base)
	if err != nil {
		t.Fatal(err)
	}
	return s
}
