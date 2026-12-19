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
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/segmentio/kafka-go"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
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
	// PartitionReaders is how many partitions are read at once. Zero means
	// all of them, which is what the broker can serve; fewer is for a box
	// that should not open that many connections.
	PartitionReaders int
	// Dialer connects to the brokers: TLS and SASL for a secured cluster
	// (see Security). Nil is PLAINTEXT.
	Dialer *kafka.Dialer
}

func dialerOr(d *kafka.Dialer) *kafka.Dialer {
	if d == nil {
		return kafka.DefaultDialer
	}
	return d
}

// Reader consumes a bounded window of a topic as record batches.
//
// Partitions are read concurrently. The window is already bounded per
// partition, so nothing about a partition's read depends on another's: each is
// fetched, decoded and built into record batches by its own goroutine, and
// Next only drains a bounded channel of finished batches. One reader walking
// the partitions in turn left the broker, the cores and the network idle for
// all but one partition at a time, and was the ceiling of the whole pipeline.
// A batch holds messages of one partition, in offset order; batches of
// different partitions interleave in whatever order they finish.
type Reader struct {
	cfg    Config
	schema *arrow.Schema
	fields []manifest.Field
	dec    *decoder
	open   opener
	jobs   []Bound // partitions with something to read
	bounds []Bound

	started bool
	cancel  context.CancelFunc
	out     chan batchResult
	read    int64
	err     error

	// Dropped counts keys no column was declared for. Reported rather than
	// silently ignored: it usually means the producer changed and the contract
	// has not. Safe to read once Next has returned io.EOF or an error.
	Dropped map[string]int64
	mu      sync.Mutex
}

type batchResult struct {
	rec arrow.Record
	err error
}

// New captures the window; partitions are connected when reading starts.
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

	d := dialerOr(cfg.Dialer)
	parts, err := d.LookupPartitions(ctx, "tcp", cfg.Brokers[0], cfg.Topic)
	if err != nil {
		return nil, fmt.Errorf("kafka: look up partitions: %w", err)
	}
	sort.Slice(parts, func(i, j int) bool { return parts[i].ID < parts[j].ID })

	var bounds []Bound
	for _, p := range parts {
		first, last, err := offsets(ctx, d, cfg.Brokers[0], cfg.Topic, p.ID)
		if err != nil {
			return nil, err
		}
		if since, ok := cfg.Since[p.ID]; ok && since > first {
			first = since
		}
		bounds = append(bounds, Bound{Partition: p.ID, First: first, Last: last})
	}
	return newReader(cfg, bounds, brokerOpener(d, cfg.Brokers, cfg.Topic)), nil
}

// newReader is New after the broker has been asked: it takes the window and a
// way to open a partition, which is all the reading needs.
func newReader(cfg Config, bounds []Bound, open opener) *Reader {
	if cfg.BatchSize <= 0 {
		cfg.BatchSize = 10000
	}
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
		dec:     newDecoder(cfg.Columns),
		open:    open,
		bounds:  bounds,
		Dropped: map[string]int64{},
	}
	for _, b := range bounds {
		if b.First < b.Last { // else nothing new in this partition
			r.jobs = append(r.jobs, b)
		}
	}
	return r
}

func offsets(ctx context.Context, d *kafka.Dialer, broker, topic string, partition int) (int64, int64, error) {
	conn, err := d.DialLeader(ctx, "tcp", broker, topic, partition)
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

// Next returns the next finished batch, or io.EOF when the whole window has
// been consumed.
func (r *Reader) Next() (arrow.Record, error) {
	if r.err != nil {
		return nil, r.err
	}
	if !r.started {
		r.start()
	}
	if r.cfg.MaxMessages > 0 && r.read >= r.cfg.MaxMessages {
		r.err = io.EOF
		return nil, io.EOF
	}
	res, ok := <-r.out
	if !ok {
		r.err = io.EOF
		return nil, io.EOF
	}
	if res.err != nil {
		r.err = res.err
		r.cancel()
		return nil, res.err
	}
	n := res.rec.NumRows()
	if max := r.cfg.MaxMessages; max > 0 && r.read+n > max {
		// A capped run reads partitions one after another (see start), so the
		// cap cuts the last batch rather than choosing among partitions.
		cut := res.rec.NewSlice(0, max-r.read)
		res.rec.Release()
		res.rec, n = cut, cut.NumRows()
	}
	r.read += n
	return res.rec, nil
}

// start launches the partition readers. A -max-messages cap means "the first N
// messages of the window", which only has a meaning if partitions are read in
// order, so a capped run uses one reader and keeps that meaning.
func (r *Reader) start() {
	r.started = true
	ctx, cancel := context.WithCancel(context.Background())
	r.cancel = cancel
	n := r.cfg.PartitionReaders
	if n <= 0 || n > len(r.jobs) {
		n = len(r.jobs)
	}
	if r.cfg.MaxMessages > 0 {
		n = 1
	}
	// A few batches per reader, not an unbounded queue: a slow writer should
	// stall the fetchers, not fill memory with decoded topic.
	r.out = make(chan batchResult, 2*n+1)
	queue := make(chan Bound, len(r.jobs))
	for _, j := range r.jobs {
		queue <- j
	}
	close(queue)
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for b := range queue {
				if err := r.readPartition(ctx, b); err != nil {
					if ctx.Err() == nil {
						r.send(ctx, batchResult{err: fmt.Errorf("kafka: read partition %d: %w", b.Partition, err)})
						cancel()
					}
					return
				}
			}
		}()
	}
	go func() {
		wg.Wait()
		close(r.out)
	}()
}

func (r *Reader) send(ctx context.Context, res batchResult) bool {
	select {
	case r.out <- res:
		return true
	case <-ctx.Done():
		if res.rec != nil {
			res.rec.Release()
		}
		return false
	}
}

// decodeSem bounds decode goroutines across all partitions at GOMAXPROCS, so
// sixteen partitions each fanning out do not become sixteen times the cores.
var decodeSem = make(chan struct{}, runtime.GOMAXPROCS(0))

// readPartition fetches one partition's window and emits it as batches of at
// most BatchSize messages, in offset order.
func (r *Reader) readPartition(ctx context.Context, b Bound) error {
	f, err := r.open(ctx, b.Partition, b.First, b.Last)
	if err != nil {
		return err
	}
	defer f.Close()
	rb := array.NewRecordBuilder(memory.NewGoAllocator(), r.schema)
	defer rb.Release()
	for {
		msgs, err := f.Fetch(ctx)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		for len(msgs) > 0 {
			n := min(len(msgs), r.cfg.BatchSize)
			rec, err := r.build(rb, b.Partition, msgs[:n])
			if err != nil {
				return err
			}
			msgs = msgs[n:]
			if !r.send(ctx, batchResult{rec: rec}) {
				return ctx.Err()
			}
		}
	}
}

// build decodes msgs — across cores, since the messages are independent —
// and appends them to rb in order, so the batch keeps the partition's order.
func (r *Reader) build(rb *array.RecordBuilder, partition int, msgs []message) (arrow.Record, error) {
	nc := r.dec.ncols
	vals := make([]string, len(msgs)*nc)
	valid := make([]bool, len(msgs)*nc)

	const minPerWorker = 256
	parts := min(cap(decodeSem), (len(msgs)+minPerWorker-1)/minPerWorker)
	parts = max(parts, 1)
	step := (len(msgs) + parts - 1) / parts
	type partOut struct {
		dropped []string
		err     error
	}
	outs := make([]partOut, parts)
	var wg sync.WaitGroup
	for p := 0; p < parts; p++ {
		lo, hi := p*step, min((p+1)*step, len(msgs))
		wg.Add(1)
		go func() {
			defer wg.Done()
			decodeSem <- struct{}{}
			defer func() { <-decodeSem }()
			o := &outs[p]
			for i := lo; i < hi; i++ {
				var err error
				o.dropped, err = r.dec.decode(msgs[i].Value,
					vals[i*nc:(i+1)*nc], valid[i*nc:(i+1)*nc], o.dropped)
				if err != nil {
					o.err = fmt.Errorf("partition %d offset %d: %w", partition, msgs[i].Offset, err)
					return
				}
			}
		}()
	}
	wg.Wait()
	for _, o := range outs {
		if o.err != nil {
			return nil, o.err
		}
	}

	rb.Reserve(len(msgs))
	for c := 0; c < nc; c++ {
		b := rb.Field(c).(*array.StringBuilder)
		for i := range msgs {
			if valid[i*nc+c] {
				b.Append(vals[i*nc+c])
			} else {
				b.AppendNull()
			}
		}
	}
	r.mu.Lock()
	for _, o := range outs {
		for _, k := range o.dropped {
			r.Dropped[k]++
		}
	}
	r.mu.Unlock()
	return rb.NewRecord(), nil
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
	if r.started {
		r.cancel()
		// Let the readers finish and release what they had already built.
		for res := range r.out {
			if res.rec != nil {
				res.rec.Release()
			}
		}
	}
	return nil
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
func Sample(ctx context.Context, dialer *kafka.Dialer, brokers []string, topic string, since map[int]int64, max int64) ([]string, []map[string]string, error) {
	if len(brokers) == 0 || topic == "" {
		return nil, nil, fmt.Errorf("kafka: brokers and topic are required")
	}
	if max <= 0 {
		max = 200
	}
	d := dialerOr(dialer)
	parts, err := d.LookupPartitions(ctx, "tcp", brokers[0], topic)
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
		first, last, err := offsets(ctx, d, brokers[0], topic, p.ID)
		if err != nil {
			return nil, nil, err
		}
		if s, ok := since[p.ID]; ok && s > first {
			first = s
		}
		if first >= last {
			continue
		}
		kr := kafka.NewReader(kafka.ReaderConfig{Brokers: brokers, Topic: topic, Partition: p.ID, MinBytes: 1, MaxBytes: 10 << 20, Dialer: d})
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
