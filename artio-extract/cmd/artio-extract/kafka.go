package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/kafkaread"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// The kafka command: a bounded window of a topic, through the same stages as
// every other source.
//
// Worth noticing how little is here. Read, validate, tokenize, write are
// already assembled; a topic only had to answer "what are the rows" and "when
// does this run stop". Nothing about protection or data quality is repeated,
// and there is no writer — which is what it means for the pattern not to
// change.
func runKafka(args []string) int {
	fs := flag.NewFlagSet("kafka", flag.ExitOnError)
	brokers := fs.String("brokers", "", "comma-separated bootstrap brokers")
	topic := fs.String("topic", "", "topic to read")
	columns := fs.String("columns", "",
		"comma-separated column names, in contract order; a topic cannot be "+
			"re-read to discover them")
	out := fs.String("out", "", "output Parquet path")
	label := fs.String("table", "", "table label for the manifest")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	resolveChain := addChainFlags(fs)
	manifestPath := fs.String("manifest", "", "manifest output path (default: <out>.manifest.json)")
	sinceOffsets := fs.String("since-watermark-value", "",
		"the offsets to resume from, as the destination table recorded them; "+
			"an alternative to -since-manifest")
	_ = fs.String("since-watermark-column", "",
		"accepted and ignored: a Kafka watermark is its offsets, and the column "+
			"name is carried only so the flags match the SQL sources'")
	since := fs.String("since-manifest", "",
		"previous manifest whose recorded end offsets become this run's start")
	maxMessages := fs.Int64("max-messages", 0, "stop after N messages (0: the whole window)")
	addSpec := fs.String("add", "", "constant columns as name:type=value[,...] (contract schema.added): the business day a control file named, stamped on every row of the window")
	var mirrors repeatable
	fs.Var(&mirrors, "mirror", "a further location every shard is written to, in the same pass; repeatable")
	emit := fs.String("emit", "", "json: print up to -max-messages decoded messages as a JSON array and stop; "+
		"a sample for whoever is authoring the contract, with the columns the messages carry. No Parquet, no manifest")
	partitionReaders := fs.Int("partition-readers", 0, "partitions read concurrently (0: all of them)")
	propsFile := fs.String("kafka-properties", os.Getenv("ARTIO_KAFKA_PROPERTIES_FILE"),
		"a Kafka client.properties file for a secured cluster: security.protocol, sasl.mechanism "+
			"(GSSAPI, PLAIN, SCRAM-SHA-256, SCRAM-SHA-512), sasl.jaas.config, sasl.kerberos.service.name, PEM ssl.truststore.location / "+
			"ssl.keystore.location (default ${ARTIO_KAFKA_PROPERTIES_FILE}; none: PLAINTEXT)")
	batch := fs.Int("batch", 10000, "rows per Parquet write batch")
	shardBytes := fs.Int64("shard-bytes", 0,
		"roll to a new output file at about this many bytes (default 128MB)")
	dqSpec := addDQFlag(fs)
	tokSpec := addTokenizeFlag(fs)
	tokWorkers := addTokenizeWorkersFlag(fs)
	vaultConc := addVaultConcurrencyFlag(fs)
	keyringConc := addKeyringConcurrencyFlag(fs)
	vaultWindow := addVaultWindowFlag(fs)
	applyPipelineFlags := addPipelineFlags(fs)
	if !parseFlags(fs, args) {
		return 2
	}
	link, err := resolveChain()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	applyPipelineFlags()

	security, err := kafkaread.LoadSecurity(*propsFile)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	dialer, err := security.Dialer()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}

	if *emit == "json" {
		// A sample is read the way a run reads, and printed the way
		// artio-decode prints one: a JSON array of objects on stdout.
		if *brokers == "" || *topic == "" {
			fmt.Fprintln(os.Stderr, "kafka -emit json requires -brokers and -topic")
			return 2
		}
		keys, rows, err := kafkaread.Sample(context.Background(), dialer, strings.Split(*brokers, ","), *topic, nil, *maxMessages)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		out := make([]map[string]any, len(rows))
		for i, r := range rows {
			o := map[string]any{}
			for _, k := range keys {
				if v, ok := r[k]; ok {
					o[k] = v
				} else {
					o[k] = nil
				}
			}
			out[i] = o
		}
		enc := json.NewEncoder(os.Stdout)
		if err := enc.Encode(struct {
			Columns []string         `json:"columns"`
			Rows    []map[string]any `json:"rows"`
		}{keys, out}); err != nil {
			return 1
		}
		return 0
	}
	if *brokers == "" || *topic == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "kafka requires -brokers, -topic and -out")
		return 2
	}
	if *label == "" {
		*label = *topic
	}
	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}

	cols := parseList(*columns)
	if len(cols) == 0 {
		fmt.Fprintln(os.Stderr,
			"kafka requires -columns: the contract's declared fields are the "+
				"schema, because a topic cannot be re-read to infer one")
		return 2
	}

	// Resume point. Recorded as the previous run's end offsets, so a rerun
	// reads what arrived since rather than what it already has.
	start := map[int]int64{}
	if *sinceOffsets != "" {
		var bounds []kafkaread.Bound
		if err := json.Unmarshal([]byte(*sinceOffsets), &bounds); err != nil {
			fmt.Fprintf(os.Stderr, "since-watermark-value offsets: %v\n", err)
			return 1
		}
		for _, b := range bounds {
			start[b.Partition] = b.Last
		}
	}
	if *since != "" {
		pm, err := manifest.Load(*since)
		if err != nil {
			fmt.Fprintf(os.Stderr, "read since-manifest: %v\n", err)
			return 1
		}
		if pm.Watermark == nil {
			fmt.Fprintf(os.Stderr, "since-manifest %s records no offsets\n", *since)
			return 1
		}
		var bounds []kafkaread.Bound
		if err := json.Unmarshal([]byte(pm.Watermark.Value), &bounds); err != nil {
			fmt.Fprintf(os.Stderr, "since-manifest offsets: %v\n", err)
			return 1
		}
		for _, b := range bounds {
			start[b.Partition] = b.Last
		}
	}

	stage, err := buildStage(*tokSpec, *label, *tokWorkers,
		vaultBudget(*vaultConc, transformWorkers()),
		keyringBudget(*keyringConc, transformWorkers()), *vaultWindow)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tokenize: %v\n", err)
		return 2
	}
	validate, err := buildValidate(*dqSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dq: %v\n", err)
		return 2
	}
	stages := assembleStages(validate, stage)

	ctx := context.Background()
	r, err := kafkaread.New(ctx, kafkaread.Config{
		Brokers: strings.Split(*brokers, ","), Topic: *topic, Columns: cols,
		Since: start, MaxMessages: *maxMessages, BatchSize: *batch,
		PartitionReaders: *partitionReaders, Dialer: dialer,
	})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	defer r.Close()

	// The added columns ride on the reader, as they do for a table: in the
	// file and the table, not in the manifest's source fields.
	added, err := parseAdded(*addSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "add: %v\n", err)
		return 2
	}
	var src pipeline.Reader = r
	if len(added) > 0 {
		cols := make([]sqlextract.AddedColumn, len(added))
		for i, a := range added {
			cols[i] = sqlextract.AddedColumn{Name: a.Name, Type: a.Type, Value: a.Value}
		}
		if src, err = sqlextract.WrapAdded(r, cols); err != nil {
			fmt.Fprintf(os.Stderr, "add: %v\n", err)
			return 2
		}
	}

	// The window to the primary and to every mirror in one pass, as the
	// unload path does: one read of the topic, N writes, byte-identical.
	sink, _, err := pipeline.NewMirrorSink(append([]string{*out}, mirrors...))
	if err != nil {
		fmt.Fprintf(os.Stderr, "open output: %v\n", err)
		return 1
	}
	w := pipeline.NewShardedWriter(sink, src.Schema(), *shardBytes)
	began := time.Now()
	rows, err := pipeline.Run(src, stages, w)
	elapsed := time.Since(began)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	m := manifest.New("kafka", *label)
	m.Description = *description
	m.Source.Query = *topic
	m.Schema.Fields = r.Fields()
	m.Schema.Fingerprint = manifest.Fingerprint(r.Fields())

	// The window, as the watermark. A topic's cursor is a set of offsets
	// rather than one value, so it travels as JSON in the same field the SQL
	// path uses for a MAX — one resume mechanism, not two.
	bounds, _ := json.Marshal(r.Bounds())
	m.Watermark = &manifest.Watermark{Column: "kafka.offsets", Value: string(bounds)}

	size, digest := recordShards(m, w.Shards(), *out, *topic)
	m.Output.Bytes, m.Output.SHA256, m.Output.Rows = size, digest, int(rows)
	m.Output.Mirrors = mirrors
	recordTokenization(m, stage)
	dqFailed := recordDQ(m, validate)

	if dropped := r.DroppedSummary(); dropped != "" {
		// Not a failure: producers add fields. But a key nobody declared is a
		// column nobody will see, and finding that out from a missing column
		// months later is worse than a line here.
		fmt.Fprintf(os.Stderr,
			"artio-extract: kafka messages carried keys no column is declared "+
				"for, dropped: %s\n", dropped)
	}

	if err := m.Finalize(*manifestPath, link); err != nil {
		fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
		return 1
	}
	fmt.Printf("artio-extract: kafka %s %d messages -> %s (%d bytes)\nmanifest: %s\n",
		*topic, rows, *out, size, *manifestPath)
	for _, b := range r.Bounds() {
		fmt.Printf("  partition %d: %s..%s\n", b.Partition,
			strconv.FormatInt(b.First, 10), strconv.FormatInt(b.Last, 10))
	}
	// On stderr, so the stdout lines the fleet scripts parse are unchanged.
	if secs := elapsed.Seconds(); secs > 0 {
		fmt.Fprintf(os.Stderr, "artio-extract: kafka %s %.0f messages/s (%d messages in %.2fs)\n",
			*topic, float64(rows)/secs, rows, secs)
	}
	if dqFailed {
		return 1
	}
	return 0
}
