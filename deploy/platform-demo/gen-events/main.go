// gen-events produces one business day of digital-banking customer events
// to a Kafka topic: logins, balance views, transfers, card controls, support
// chats — the stream a retail bank's channels emit all day and the platform
// reads once a day, as a bounded window.
//
// Every event is a JSON object; several of its fields are personal data —
// the customer's email, the IP address the session came from, the device —
// which is the point: a stream is a source like any other, and the contract
// protects it the same way.
//
//	gen-events -brokers 127.0.0.1:9094 -topic retail.customer-events -day 1 -events 1000000
package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- math/rand only draws the synthetic event stream, seeded from -seed (default -day*7919) so a day replays identically; nothing secret comes from it
	"math/rand"
	"os"
	"time"

	"github.com/segmentio/kafka-go"
)

var (
	eventTypes = []string{"LOGIN", "LOGIN", "LOGIN", "BALANCE_VIEW", "BALANCE_VIEW", "TRANSFER", "BILL_PAY",
		"CARD_LOCK", "CARD_UNLOCK", "STATEMENT_VIEW", "SUPPORT_CHAT", "PROFILE_UPDATE", "LOGOUT", "LOGOUT"}
	channels = []string{"APP", "APP", "APP", "WEB", "WEB", "IVR"}
	devices  = []string{"iPhone 15", "iPhone 14", "Pixel 8", "Galaxy S24", "iPad", "Chrome/macOS", "Edge/Windows", "Safari/macOS", "Firefox/Linux"}
	outcomes = []string{"OK", "OK", "OK", "OK", "OK", "OK", "OK", "DECLINED", "TIMEOUT", "MFA_FAILED"}
	domains  = []string{"gmail.com", "outlook.com", "yahoo.ca", "icloud.com", "hotmail.com", "shaw.ca", "rogers.com"}
	first    = []string{"olivia", "liam", "emma", "noah", "ava", "ethan", "sophia", "lucas", "mia", "mason", "amelia", "logan", "priya", "arjun", "wei", "chen", "fatima", "omar"}
	last     = []string{"smith", "brown", "tremblay", "martin", "roy", "wilson", "lee", "singh", "patel", "nguyen", "kim", "gagnon", "taylor", "campbell", "anderson"}
)

type event struct {
	EventID     string  `json:"event_id"`
	EventTS     string  `json:"event_ts"`
	CustomerID  int64   `json:"customer_id"`
	SessionID   string  `json:"session_id"`
	EventType   string  `json:"event_type"`
	Channel     string  `json:"channel"`
	Device      string  `json:"device"`
	IPAddress   string  `json:"ip_address"`
	Email       string  `json:"email"`
	Outcome     string  `json:"outcome"`
	AmountCents int64   `json:"amount_cents"`
	BranchCode  string  `json:"branch_code"`
	LatencyMS   int     `json:"latency_ms"`
	Score       float64 `json:"risk_score"`
}

func main() {
	brokers := flag.String("brokers", "127.0.0.1:9094", "bootstrap brokers")
	topic := flag.String("topic", "retail.customer-events", "topic to produce to")
	day := flag.Int("day", 1, "business day (1..): 2026-09-0<day>")
	n := flag.Int("events", 1000000, "events to produce")
	customers := flag.Int64("customers", 10000000, "customer id range")
	seed := flag.Int64("seed", 0, "random seed (0: the day)")
	flag.Parse()
	if *seed == 0 {
		*seed = int64(*day) * 7919
	}
	rng := rand.New(rand.NewSource(*seed)) // #nosec G404 -- rng is seeded from -seed (or -day) for reproducible synthetic events; no key, token or nonce is drawn from it
	date := fmt.Sprintf("2026-09-%02d", *day)

	ctx := context.Background()
	conn, err := kafka.DialContext(ctx, "tcp", *brokers)
	if err != nil {
		fmt.Fprintln(os.Stderr, "connect:", err)
		os.Exit(1)
	}
	// The topic, six partitions, as a producer's first message would create
	// it; created explicitly so the partition count is on the record.
	if err := conn.CreateTopics(kafka.TopicConfig{Topic: *topic, NumPartitions: 6, ReplicationFactor: 1}); err != nil {
		fmt.Fprintln(os.Stderr, "create topic:", err)
	}
	conn.Close()

	w := &kafka.Writer{Addr: kafka.TCP(*brokers), Topic: *topic, Balancer: &kafka.Hash{},
		BatchSize: 2000, BatchBytes: 8 << 20, BatchTimeout: 50 * time.Millisecond, RequiredAcks: kafka.RequireOne, Async: false}
	defer w.Close()

	start := time.Now()
	batch := make([]kafka.Message, 0, 2000)
	flush := func() {
		if len(batch) == 0 {
			return
		}
		if err := w.WriteMessages(ctx, batch...); err != nil {
			fmt.Fprintln(os.Stderr, "write:", err)
			os.Exit(1)
		}
		batch = batch[:0]
	}
	for i := 0; i < *n; i++ {
		cid := rng.Int63n(*customers) + 1
		// Active customers cluster: a third of the day's events come from a
		// small, busy slice of the base, as they do.
		if rng.Intn(3) == 0 {
			cid = rng.Int63n(200000) + 1
		}
		et := eventTypes[rng.Intn(len(eventTypes))]
		var amount int64
		if et == "TRANSFER" || et == "BILL_PAY" {
			amount = int64(rng.Intn(250000) + 500)
		}
		sec := rng.Intn(86400)
		ev := event{
			EventID:     fmt.Sprintf("%s-%09d", date, i+1),
			EventTS:     fmt.Sprintf("%sT%02d:%02d:%02dZ", date, sec/3600, sec%3600/60, sec%60),
			CustomerID:  cid,
			SessionID:   fmt.Sprintf("s%08x%04x", rng.Uint32(), rng.Intn(65536)),
			EventType:   et,
			Channel:     channels[rng.Intn(len(channels))],
			Device:      devices[rng.Intn(len(devices))],
			IPAddress:   fmt.Sprintf("%d.%d.%d.%d", 10+rng.Intn(200), rng.Intn(256), rng.Intn(256), 1+rng.Intn(254)),
			Email:       fmt.Sprintf("%s.%s%d@%s", first[cid%int64(len(first))], last[(cid/7)%int64(len(last))], cid%997, domains[cid%int64(len(domains))]),
			Outcome:     outcomes[rng.Intn(len(outcomes))],
			AmountCents: amount,
			BranchCode:  fmt.Sprintf("BR%03d", 1+cid%60),
			LatencyMS:   20 + rng.Intn(1800),
			Score:       float64(rng.Intn(1000)) / 1000,
		}
		b, _ := json.Marshal(ev)
		batch = append(batch, kafka.Message{Key: []byte(fmt.Sprint(cid)), Value: b, Time: time.Now()})
		if len(batch) == cap(batch) {
			flush()
		}
	}
	flush()
	fmt.Printf("gen-events: %d events for %s to %s on %s in %s\n", *n, date, *topic, *brokers, time.Since(start).Round(time.Millisecond))
}
