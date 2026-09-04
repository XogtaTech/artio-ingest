// Package kafkaread is the read stage for a Kafka topic.
//
// It is a Reader and nothing else — no Parquet writer, no tokenization, no
// checks — which is the point of the pipeline: a stream is a source like any
// other, and validate, tokenize and write are the same stages a database
// extract goes through. Before the stages were separated this would have meant
// a sixth Parquet writer and a sixth place to remember to protect a column.
//
// Two decisions a topic forces that a table does not:
//
// The run has to end. A topic has no end, so the reader takes the current end
// offset of every partition at start and stops there. Messages produced during
// the run belong to the next one. That is the same bounded-window rule the SQL
// watermark path already uses — MAX is read before the extract, not after —
// and for the same reason: a window that moves while you read it cannot be
// resumed from.
//
// The columns come from the contract, not the data. A JSONL file can be read
// twice, so its columns are the union of the keys actually present. A topic
// cannot, and a schema inferred from whatever a run happened to consume would
// change the contract fingerprint from one run to the next — which is drift
// detection reporting drift in itself. So the contract's declared fields are
// the schema, a message missing one yields null, and a key nobody declared is
// dropped and counted.
package kafkaread

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/segmentio/kafka-go"

	"github.com/XogtaTech/snook-extract/internal/manifest"
)

// Bound is where one partition's read starts and stops.
type Bound struct {
	Partition int   `json:"partition"`
	First     int64 `json:"first"`
	Last      int64 `json:"last"` // exclusive: the end offset at start of run
}

// Config describes the topic to read.
type Config struct {
	Brokers []string
	Topic   string
	// Columns are the contract's declared fields, in order. Every value is
	// read as text, exactly as the JSONL converter does: a message has no
	// declared types, and inventing them here would put a guess in the
	// contract that drift detection would then enforce.
	Columns []string
	// Since is the previous run's end offsets, keyed by partition. Absent
	// means start at the beginning of each partition.
	Since map[int]int64
	// MaxMessages caps a run. Zero means the whole window.
	MaxMessages int64
	BatchSize   int
}

// Reader consumes a bounded window of a topic as record batches.
type Reader struct {
	cfg     Config
	schema  *arrow.Schema
	fields  []manifest.Field
	rb      *array.RecordBuilder
	readers []*partitionReader
	idx     int
	read    int64

	// Dropped counts keys no column was declared for. Reported rather than
	// silently ignored: it usually means the producer changed and the contract
	// has not.
	Dropped map[string]int64
	bounds  []Bound
}

type partitionReader struct {
	r     *kafka.Reader
	last  int64
	part  int
	spent bool
}

// New captures the window and prepares one reader per partition.
func New(ctx context.Context, cfg Config) (*Reader, error) {
	if len(cfg.Brokers) == 0 || cfg.Topic == "" {
		return nil, fmt.Errorf("kafka: brokers and topic are required")
	}
	if len(cfg.Columns) == 0 {
		return nil, fmt.Errorf(
			"kafka: no columns declared. A topic cannot be re-read to discover " +
				"them, and inferring them per run would move the contract " +
				"fingerprint; declare schema.fields in the contract")
	}
	if cfg.BatchSize <= 0 {
		cfg.BatchSize = 10000
	}

	parts, err := kafka.LookupPartitions(ctx, "tcp", cfg.Brokers[0], cfg.Topic)
	if err != nil {
		return nil, fmt.Errorf("kafka: look up partitions: %w", err)
	}
	sort.Slice(parts, func(i, j int) bool { return parts[i].ID < parts[j].ID })

	afields := make([]arrow.Field, len(cfg.Columns))
	mfields := make([]manifest.Field, len(cfg.Columns))
	for i, c := range cfg.Columns {
		afields[i] = arrow.Field{Name: c, Type: arrow.BinaryTypes.String, Nullable: true}
		mfields[i] = manifest.Field{Name: c, Type: "string", Nullable: true}
	}

	r := &Reader{
		cfg:     cfg,
		schema:  arrow.NewSchema(afields, nil),
		fields:  mfields,
		Dropped: map[string]int64{},
	}
	r.rb = array.NewRecordBuilder(memory.NewGoAllocator(), r.schema)

	for _, p := range parts {
		first, last, err := offsets(ctx, cfg.Brokers[0], cfg.Topic, p.ID)
		if err != nil {
			r.closeAll()
			return nil, err
		}
		if since, ok := cfg.Since[p.ID]; ok && since > first {
			first = since
		}
		r.bounds = append(r.bounds, Bound{Partition: p.ID, First: first, Last: last})
		if first >= last {
			continue // nothing new in this partition
		}
		kr := kafka.NewReader(kafka.ReaderConfig{
			Brokers:   cfg.Brokers,
			Topic:     cfg.Topic,
			Partition: p.ID,
			MinBytes:  1,
			MaxBytes:  10 << 20,
		})
		if err := kr.SetOffset(first); err != nil {
			kr.Close()
			r.closeAll()
			return nil, fmt.Errorf("kafka: seek partition %d: %w", p.ID, err)
		}
		r.readers = append(r.readers, &partitionReader{r: kr, last: last, part: p.ID})
	}
	return r, nil
}

func offsets(ctx context.Context, broker, topic string, partition int) (int64, int64, error) {
	conn, err := kafka.DialLeader(ctx, "tcp", broker, topic, partition)
	if err != nil {
		return 0, 0, fmt.Errorf("kafka: dial partition %d: %w", partition, err)
	}
	defer conn.Close()
	first, last, err := conn.ReadOffsets()
	if err != nil {
		return 0, 0, fmt.Errorf("kafka: offsets for partition %d: %w", partition, err)
	}
	return first, last, nil
}

func (r *Reader) Schema() *arrow.Schema    { return r.schema }
func (r *Reader) Fields() []manifest.Field { return r.fields }

// Bounds are the window this run read, for the manifest. The next run passes
// Last back as Since and continues from there.
func (r *Reader) Bounds() []Bound { return r.bounds }

// Next fills one batch, moving on to the next partition as each is exhausted.
func (r *Reader) Next() (arrow.Record, error) {
	held := 0
	for held < r.cfg.BatchSize {
		if r.cfg.MaxMessages > 0 && r.read >= r.cfg.MaxMessages {
			break
		}
		pr := r.current()
		if pr == nil {
			break
		}
		msg, err := pr.r.ReadMessage(context.Background())
		if err != nil {
			if err == io.EOF {
				pr.spent = true
				continue
			}
			return nil, fmt.Errorf("kafka: read partition %d: %w", pr.part, err)
		}
		if msg.Offset >= pr.last {
			// Past the window this run captured. The message belongs to the
			// next run, and reading it would make the window unreproducible.
			pr.spent = true
			continue
		}
		if err := r.appendMessage(msg.Value); err != nil {
			return nil, fmt.Errorf("kafka: partition %d offset %d: %w",
				pr.part, msg.Offset, err)
		}
		held++
		r.read++
		if msg.Offset+1 >= pr.last {
			pr.spent = true
		}
	}
	if held == 0 {
		return nil, io.EOF
	}
	return r.rb.NewRecord(), nil
}

func (r *Reader) current() *partitionReader {
	for r.idx < len(r.readers) {
		if !r.readers[r.idx].spent {
			return r.readers[r.idx]
		}
		r.readers[r.idx].r.Close()
		r.idx++
	}
	return nil
}

func (r *Reader) appendMessage(raw []byte) error {
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return fmt.Errorf("message is not a JSON object: %w", err)
	}
	for i, name := range r.cfg.Columns {
		b := r.rb.Field(i).(*array.StringBuilder)
		v, ok := obj[name]
		if !ok || v == nil {
			b.AppendNull()
			continue
		}
		b.Append(scalar(v))
	}
	for k := range obj {
		declared := false
		for _, name := range r.cfg.Columns {
			if k == name {
				declared = true
				break
			}
		}
		if !declared {
			r.Dropped[k]++
		}
	}
	return nil
}

// scalar renders a JSON value as text, matching the JSONL converter so the two
// paths cannot disagree about what a number or a boolean looks like.
func scalar(v any) string {
	switch t := v.(type) {
	case string:
		return t
	case bool:
		return strconv.FormatBool(t)
	case float64:
		// Integers arrive as float64 and should not gain a ".0".
		if t == float64(int64(t)) {
			return strconv.FormatInt(int64(t), 10)
		}
		return strconv.FormatFloat(t, 'g', -1, 64)
	case nil:
		return ""
	default:
		b, err := json.Marshal(t)
		if err != nil {
			return fmt.Sprint(t)
		}
		return string(b)
	}
}

func (r *Reader) Close() error {
	r.closeAll()
	if r.rb != nil {
		r.rb.Release()
	}
	return nil
}

func (r *Reader) closeAll() {
	for _, pr := range r.readers {
		pr.r.Close()
	}
}

// DroppedSummary renders the undeclared keys for a warning, most frequent
// first.
func (r *Reader) DroppedSummary() string {
	if len(r.Dropped) == 0 {
		return ""
	}
	keys := make([]string, 0, len(r.Dropped))
	for k := range r.Dropped {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool { return r.Dropped[keys[i]] > r.Dropped[keys[j]] })
	var b strings.Builder
	for i, k := range keys {
		if i > 0 {
			b.WriteString(", ")
		}
		fmt.Fprintf(&b, "%s (%d)", k, r.Dropped[k])
	}
	return b.String()
}

// Sample reads up to max messages from the start of the window — the first
// offset of every partition, or Since — and returns them decoded, with the
// keys in the order they were first seen.
//
// This is what a person authoring a contract needs and what a run must never
// do: look at the data to find out what the columns are. A run's columns are
// the contract's, or its fingerprint would move with whatever it happened to
// consume; a reviewer's are whatever the messages carry, which is the only
// way to decide what to declare and what to protect. The same reader, the
// same decoding, so what the reviewer sees is what the run will read.
func Sample(ctx context.Context, brokers []string, topic string, since map[int]int64, max int64) ([]string, []map[string]string, error) {
	if len(brokers) == 0 || topic == "" {
		return nil, nil, fmt.Errorf("kafka: brokers and topic are required")
	}
	if max <= 0 {
		max = 200
	}
	parts, err := kafka.LookupPartitions(ctx, "tcp", brokers[0], topic)
	if err != nil {
		return nil, nil, fmt.Errorf("kafka: look up partitions: %w", err)
	}
	sort.Slice(parts, func(i, j int) bool { return parts[i].ID < parts[j].ID })
	var keys []string
	seen := map[string]bool{}
	var rows []map[string]string
	for _, p := range parts {
		if int64(len(rows)) >= max {
			break
		}
		first, last, err := offsets(ctx, brokers[0], topic, p.ID)
		if err != nil {
			return nil, nil, err
		}
		if s, ok := since[p.ID]; ok && s > first {
			first = s
		}
		if first >= last {
			continue
		}
		kr := kafka.NewReader(kafka.ReaderConfig{Brokers: brokers, Topic: topic, Partition: p.ID, MinBytes: 1, MaxBytes: 10 << 20})
		if err := kr.SetOffset(first); err != nil {
			kr.Close()
			return nil, nil, fmt.Errorf("kafka: seek partition %d: %w", p.ID, err)
		}
		for int64(len(rows)) < max {
			msg, err := kr.ReadMessage(ctx)
			if err != nil {
				if err == io.EOF {
					break
				}
				kr.Close()
				return nil, nil, fmt.Errorf("kafka: read partition %d: %w", p.ID, err)
			}
			if msg.Offset >= last {
				break
			}
			var obj map[string]any
			if err := json.Unmarshal(msg.Value, &obj); err != nil {
				kr.Close()
				return nil, nil, fmt.Errorf("kafka: partition %d offset %d: message is not a JSON object: %w", p.ID, msg.Offset, err)
			}
			// Keys in the message's own order are not available from a map;
			// first appearance, then the rest alphabetically within a message,
			// is the closest a reader gets to "as the producer wrote them".
			names := make([]string, 0, len(obj))
			for k := range obj {
				names = append(names, k)
			}
			sort.Strings(names)
			row := map[string]string{}
			for _, k := range names {
				if !seen[k] {
					seen[k] = true
					keys = append(keys, k)
				}
				if obj[k] != nil {
					row[k] = scalar(obj[k])
				}
			}
			rows = append(rows, row)
			if msg.Offset+1 >= last {
				break
			}
		}
		kr.Close()
	}
	return keys, rows, nil
}
