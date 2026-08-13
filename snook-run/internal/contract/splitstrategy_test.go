package contract

import "strings"
import "testing"

// How a parallel read is divided used to be an environment variable, which put
// it in whoever's shell ran the pipeline rather than in the pipeline. These
// pin the contract half of moving it: a bad value is refused at author time,
// when someone is there to read the message.

func splitContract(strategy string) *Contract {
	c := patientContract()
	c.Extract = Extract{Parallel: 4, PartitionColumn: "PATIENT_ID", SplitStrategy: strategy}
	return c
}

func TestSplitStrategyAccepted(t *testing.T) {
	for _, s := range []string{"", "range", "ntile", "pagination"} {
		if err := splitContract(s).Validate(); err != nil {
			t.Errorf("split_strategy %q rejected: %v", s, err)
		}
	}
}

func TestUnknownSplitStrategyRefused(t *testing.T) {
	// Silently ignoring it would leave a contract that reads as though it had
	// asked for something, and a run that quietly did something else.
	err := splitContract("percentile").Validate()
	if err == nil {
		t.Fatal("split_strategy \"percentile\" was accepted")
	}
	if !strings.Contains(err.Error(), "percentile") {
		t.Errorf("error does not name the offending value: %v", err)
	}
}

func TestSplitStrategyIsNotPartOfTheFingerprint(t *testing.T) {
	// It changes how the source is read, not what comes back. Folding it in
	// would make a tuning change look like the schema had drifted.
	a := splitContract("")
	b := splitContract("ntile")
	if a.Fingerprint() != b.Fingerprint() {
		t.Fatal("choosing a split strategy changed the schema fingerprint")
	}
}
