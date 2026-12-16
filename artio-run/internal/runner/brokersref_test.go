package runner

import (
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

func kafkaRunContract() *contract.Contract {
	c := testContract(contract.FlowDirectIngest, "/land/input.parquet")
	c.Source = contract.Source{Kind: "kafka", Topic: "retail.events"}
	c.Transfer = nil
	return c
}

// firstLoad is a destination with no table yet: the first window of a topic.
func firstLoad(t *testing.T) Options { return fakeLoad(t, "absent", 0) }

// brokers_ref is resolved when the run starts, and the extract is handed the
// address, not the reference.
func TestKafkaBrokersRefReachesTheExtract(t *testing.T) {
	t.Setenv("TEST_BROKERS", "127.0.0.1:9095\n")
	c := kafkaRunContract()
	c.Source.BrokersRef = "env:TEST_BROKERS"

	argv, _, err := extractArgv(c, "/run/extract.manifest.json", t.TempDir(), firstLoad(t))
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-brokers"); got != "127.0.0.1:9095" {
		t.Fatalf("-brokers=%q, want 127.0.0.1:9095; argv=%v", got, argv)
	}
}

func TestKafkaPlainBrokersReachTheExtract(t *testing.T) {
	c := kafkaRunContract()
	c.Source.Brokers = "127.0.0.1:9094"

	argv, _, err := extractArgv(c, "/run/extract.manifest.json", t.TempDir(), firstLoad(t))
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-brokers"); got != "127.0.0.1:9094" {
		t.Fatalf("-brokers=%q; argv=%v", got, argv)
	}
}

// A reference that resolves to nothing stops the run before the extract, and
// says which field it was.
func TestKafkaBrokersRefUnresolvedStopsTheRun(t *testing.T) {
	c := kafkaRunContract()
	c.Source.BrokersRef = "env:TEST_BROKERS_NOT_SET"

	if _, _, err := extractArgv(c, "/run/extract.manifest.json", t.TempDir(), firstLoad(t)); err == nil {
		t.Fatal("an unresolvable brokers_ref started the extract")
	}
}
