package kafkaread

import (
	"context"
	"fmt"
	"io"
	"time"

	"github.com/segmentio/kafka-go"
)

// message is what the decode stage needs of a Kafka record.
type message struct {
	Offset int64
	Value  []byte
}

// fetcher reads one partition's window. It exists so the parallel machinery
// can be tested without a broker: the real one is a kafka.Conn, the test one
// is a slice.
type fetcher interface {
	// Fetch returns the next run of messages, all below the window's end, in
	// offset order. It returns io.EOF, with no messages, once the window is
	// consumed.
	Fetch(ctx context.Context) ([]message, error)
	Close() error
}

// opener starts a fetcher for [first, last) of a partition.
type opener func(ctx context.Context, partition int, first, last int64) (fetcher, error)

const (
	// fetchMinBytes lets the broker hold a response until it is worth the
	// round trip. At 1 byte every response was a handful of messages and the
	// run was bounded by round trips rather than by the broker's bandwidth.
	fetchMinBytes = 1 << 20
	fetchMaxBytes = 10 << 20
	// fetchMaxWait keeps the tail of a partition honest: when fewer than
	// fetchMinBytes remain the broker answers after this long, so a partition
	// near its end flushes instead of waiting for data that is not coming.
	fetchMaxWait = 250 * time.Millisecond
)

type connFetcher struct {
	conn *kafka.Conn
	next int64
	last int64
}

func brokerOpener(d *kafka.Dialer, brokers []string, topic string) opener {
	return func(ctx context.Context, partition int, first, last int64) (fetcher, error) {
		conn, err := d.DialLeader(ctx, "tcp", brokers[0], topic, partition)
		if err != nil {
			return nil, fmt.Errorf("kafka: dial partition %d: %w", partition, err)
		}
		if _, err := conn.Seek(first, kafka.SeekAbsolute); err != nil {
			conn.Close()
			return nil, fmt.Errorf("kafka: seek partition %d: %w", partition, err)
		}
		return &connFetcher{conn: conn, next: first, last: last}, nil
	}
}

// A Conn rather than a kafka.Reader: the Reader hands messages out one at a
// time through its own goroutine and channel, which is a lock and a hand-off
// per 150-byte message. A batch is read in one pass off the response buffer.
func (f *connFetcher) Fetch(ctx context.Context) ([]message, error) {
	for f.next < f.last {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		batch := f.conn.ReadBatchWith(kafka.ReadBatchConfig{
			MinBytes: fetchMinBytes, MaxBytes: fetchMaxBytes, MaxWait: fetchMaxWait,
		})
		var out []message
		for {
			m, err := batch.ReadMessage()
			if err != nil {
				if err == io.EOF {
					break
				}
				batch.Close()
				return nil, fmt.Errorf("partition read: %w", err)
			}
			if m.Offset >= f.last {
				// Past the window this run captured: it belongs to the next
				// run, and reading it would make the window unreproducible.
				f.next = f.last
				break
			}
			out = append(out, message{Offset: m.Offset, Value: m.Value})
			f.next = m.Offset + 1
		}
		if err := batch.Close(); err != nil && len(out) == 0 {
			return nil, fmt.Errorf("partition read: %w", err)
		}
		if len(out) > 0 {
			return out, nil
		}
		// An empty response: the broker's MaxWait elapsed with nothing new.
	}
	return nil, io.EOF
}

func (f *connFetcher) Close() error { return f.conn.Close() }
