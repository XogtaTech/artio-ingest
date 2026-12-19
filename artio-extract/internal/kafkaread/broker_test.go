package kafkaread

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/segmentio/kafka-go"
)

// The tests in this file talk to a real broker, named by ARTIO_KAFKA_TEST_BROKERS
// (host:port), and are skipped without one. CI runs them against an
// apache/kafka 4.x service container.
//
// Why a real broker: Kafka 4.0 removed the oldest version of most protocol
// APIs (KIP-896), and a client that still sends one of them fails only on the
// wire. Every request this package and the estate's producer make goes through
// here: ApiVersions, Metadata (partition lookup and leader), ListOffsets (the
// window), Fetch (the batch path and the Reader used by Sample), CreateTopics,
// Produce (kafka.Writer) and the consumer-group calls (FindCoordinator,
// JoinGroup, SyncGroup, Heartbeat, OffsetCommit, OffsetFetch, LeaveGroup),
// which the reader does not use today but a group-managed consumer would.

func testBroker(t *testing.T) string {
	t.Helper()
	b := os.Getenv("ARTIO_KAFKA_TEST_BROKERS")
	if b == "" {
		t.Skip("ARTIO_KAFKA_TEST_BROKERS is not set; no broker to test against")
	}
	return strings.Split(b, ",")[0]
}

// testDialer connects the way the broker under test is secured:
// ARTIO_KAFKA_TEST_PROPERTIES names a client.properties (TLS, SASL), read by
// the same LoadSecurity a run uses. Unset is PLAINTEXT.
func testDialer(t *testing.T) *kafka.Dialer {
	t.Helper()
	sec, err := LoadSecurity(os.Getenv("ARTIO_KAFKA_TEST_PROPERTIES"))
	if err != nil {
		t.Fatal(err)
	}
	d, err := sec.Dialer()
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("connecting with %s", sec)
	return d
}

// seedTopic creates a topic of parts partitions through the controller and
// writes n JSON messages to it with kafka.Writer, as deploy/platform-demo's
// event generator does.
func seedTopic(t *testing.T, ctx context.Context, broker string, parts, n int) string {
	t.Helper()
	topic := fmt.Sprintf("artio-kafkaread-%d", time.Now().UnixNano())

	d := testDialer(t)
	conn, err := d.DialContext(ctx, "tcp", broker)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	defer conn.Close()
	ctl, err := conn.Controller()
	if err != nil {
		t.Fatalf("controller (metadata): %v", err)
	}
	cc, err := d.DialContext(ctx, "tcp", net.JoinHostPort(ctl.Host, strconv.Itoa(ctl.Port)))
	if err != nil {
		t.Fatalf("dial controller: %v", err)
	}
	defer cc.Close()
	if err := cc.CreateTopics(kafka.TopicConfig{Topic: topic, NumPartitions: parts, ReplicationFactor: 1}); err != nil {
		t.Fatalf("create topic: %v", err)
	}

	w := &kafka.Writer{
		Addr: kafka.TCP(broker), Topic: topic, Balancer: &kafka.Hash{},
		BatchSize: 500, BatchTimeout: 20 * time.Millisecond, RequiredAcks: kafka.RequireAll,
		Transport: &kafka.Transport{TLS: d.TLS, SASL: d.SASLMechanism},
	}
	defer w.Close()
	msgs := make([]kafka.Message, 0, n)
	for i := 0; i < n; i++ {
		msgs = append(msgs, kafka.Message{
			Key:   []byte(strconv.Itoa(i)),
			Value: []byte(fmt.Sprintf(`{"id":%d,"pan":"4111%012d","name":"n%d","extra":true}`, i, i, i)),
		})
	}
	// A new topic's leaders take a moment to be elected; the writer reports
	// that as a retriable error rather than waiting.
	deadline := time.Now().Add(30 * time.Second)
	for {
		err = w.WriteMessages(ctx, msgs...)
		if err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("produce: %v", err)
		}
		time.Sleep(500 * time.Millisecond)
	}
	return topic
}

func TestBrokerWindowReadsEveryMessage(t *testing.T) {
	broker := testBroker(t)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	const n, parts = 5000, 4
	topic := seedTopic(t, ctx, broker, parts, n)

	r, err := New(ctx, Config{Brokers: []string{broker}, Topic: topic, Columns: []string{"id", "pan", "name"}, BatchSize: 700, Dialer: testDialer(t)})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	defer r.Close()
	if got := len(r.Bounds()); got != parts {
		t.Fatalf("bounds for %d partitions, want %d", got, parts)
	}
	var window int64
	for _, b := range r.Bounds() {
		window += b.Last - b.First
	}
	if window != n {
		t.Fatalf("window holds %d messages, want %d", window, n)
	}

	seen := map[string]bool{}
	var rows int64
	for {
		rec, err := r.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatalf("Next: %v", err)
		}
		ids := rec.Column(0).(*array.String)
		pans := rec.Column(1).(*array.String)
		for i := 0; i < ids.Len(); i++ {
			seen[ids.Value(i)] = true
			if !strings.HasPrefix(pans.Value(i), "4111") {
				t.Fatalf("row %d: pan %q", i, pans.Value(i))
			}
		}
		rows += rec.NumRows()
		rec.Release()
	}
	if rows != n || len(seen) != n {
		t.Fatalf("read %d rows (%d distinct ids), want %d", rows, len(seen), n)
	}
	if r.Dropped["extra"] != n {
		t.Fatalf("undeclared key counted %d times, want %d", r.Dropped["extra"], n)
	}

	// The next run continues from this one's end: nothing new, nothing read.
	since := map[int]int64{}
	for _, b := range r.Bounds() {
		since[b.Partition] = b.Last
	}
	r2, err := New(ctx, Config{Brokers: []string{broker}, Topic: topic, Columns: []string{"id"}, Since: since, Dialer: testDialer(t)})
	if err != nil {
		t.Fatalf("New (continuing): %v", err)
	}
	defer r2.Close()
	if _, err := r2.Next(); err != io.EOF {
		t.Fatalf("continuing run: want io.EOF, got %v", err)
	}
}

func TestBrokerSample(t *testing.T) {
	broker := testBroker(t)
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	topic := seedTopic(t, ctx, broker, 2, 300)

	keys, rows, err := Sample(ctx, testDialer(t), []string{broker}, topic, nil, 50)
	if err != nil {
		t.Fatalf("Sample: %v", err)
	}
	if len(rows) != 50 {
		t.Fatalf("sampled %d rows, want 50", len(rows))
	}
	if strings.Join(keys, ",") != "extra,id,name,pan" {
		t.Fatalf("keys %v", keys)
	}
}

// A consumer group end to end: join, sync, fetch, commit, heartbeat, leave,
// then a second member resumes from the committed offset.
func TestBrokerConsumerGroup(t *testing.T) {
	broker := testBroker(t)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	const n = 200
	topic := seedTopic(t, ctx, broker, 1, n)
	group := topic + "-group"

	read := func(want int) int64 {
		r := kafka.NewReader(kafka.ReaderConfig{
			Brokers: []string{broker}, Topic: topic, GroupID: group,
			StartOffset: kafka.FirstOffset, HeartbeatInterval: time.Second,
			SessionTimeout: 10 * time.Second, MaxWait: 250 * time.Millisecond,
			Dialer: testDialer(t),
		})
		defer r.Close()
		var last int64 = -1
		for i := 0; i < want; i++ {
			m, err := r.FetchMessage(ctx)
			if err != nil {
				t.Fatalf("group fetch: %v", err)
			}
			if err := r.CommitMessages(ctx, m); err != nil {
				t.Fatalf("commit: %v", err)
			}
			last = m.Offset
		}
		return last
	}
	if last := read(n / 2); last != n/2-1 {
		t.Fatalf("first member ended at offset %d, want %d", last, n/2-1)
	}
	// The second member starts where the group committed, not at the start.
	if last := read(n / 2); last != n-1 {
		t.Fatalf("second member ended at offset %d, want %d", last, n-1)
	}
}
