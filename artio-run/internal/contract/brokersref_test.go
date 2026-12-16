package contract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func kafkaContract(t *testing.T, source string) (*Contract, error) {
	t.Helper()
	p := filepath.Join(t.TempDir(), "events.yaml")
	yaml := `contract: 1
name: events
source:
  kind: kafka
` + source + `  topic: retail.events
schema:
  fields:
    - {name: event_id, type: string, nullable: false}
destination:
  catalog: {provider: rest, uri: https://cat}
  table: raw.events
  landed_prefix: s3://landing/events
  load: {mode: append}
`
	if err := os.WriteFile(p, []byte(yaml), 0o644); err != nil {
		t.Fatal(err)
	}
	return Load(p)
}

// The brokers are an address that differs from machine to machine (the demo
// moves Kafka off a port another program holds), so a contract can name them
// by reference instead of writing one machine's address into the file.
func TestKafkaBrokersByReference(t *testing.T) {
	c, err := kafkaContract(t, "  brokers_ref: env:EVENTS_BROKERS\n")
	if err != nil {
		t.Fatalf("brokers_ref refused: %v", err)
	}
	if c.Source.BrokersRef != "env:EVENTS_BROKERS" || c.Source.Brokers != "" {
		t.Fatalf("source = %+v", c.Source)
	}
}

func TestKafkaBrokersStillWrittenPlainly(t *testing.T) {
	if _, err := kafkaContract(t, "  brokers: 127.0.0.1:9094\n"); err != nil {
		t.Fatalf("plain brokers refused: %v", err)
	}
}

func TestKafkaBrokersExactlyOnce(t *testing.T) {
	_, err := kafkaContract(t, "  brokers: 127.0.0.1:9094\n  brokers_ref: env:EVENTS_BROKERS\n")
	if err == nil || !strings.Contains(err.Error(), "not both") {
		t.Fatalf("both accepted, or refused for the wrong reason: %v", err)
	}
	_, err = kafkaContract(t, "")
	if err == nil || !strings.Contains(err.Error(), "requires brokers") {
		t.Fatalf("neither accepted, or refused for the wrong reason: %v", err)
	}
}

// A reference is a reference: an address pasted into brokers_ref is refused
// the way a value in dsn_ref is, rather than read as a backend's name.
func TestKafkaBrokersRefMustBeAReference(t *testing.T) {
	_, err := kafkaContract(t, "  brokers_ref: 127.0.0.1:9094\n")
	if err == nil {
		t.Fatal("an address in brokers_ref was accepted as a reference")
	}
}
