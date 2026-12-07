package runner

import (
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// A budget the author set in the contract has to reach the process that spends
// it. The failure this guards against is quiet: the contract records a CPU
// limit, whoever reviewed it believes the source system is protected, and the
// extract takes whatever it likes because the flag was never passed.
func TestTokenizeWorkersReachesTheExtract(t *testing.T) {
	t.Setenv("TEST_DSN", "postgres://u:p@h/db")
	c := tokenizingContract()
	c.Extract.TokenizeWorkers = 6

	argv, _, err := extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-tokenize-workers"); got != "6" {
		t.Fatalf("-tokenize-workers=%q, want 6; argv=%v", got, argv)
	}
}

// Unset means the engine's default, and the default belongs in one place. A
// flag carrying 0 would put a second answer in argv and in the run manifest.
func TestUnsetWorkersIsNotPassed(t *testing.T) {
	t.Setenv("TEST_DSN", "postgres://u:p@h/db")
	c := tokenizingContract()

	argv, _, err := extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-tokenize-workers"); got != "" {
		t.Fatalf("an unset budget became %q; argv=%v", got, argv)
	}
}

// The CPU budget is meaningless on a run that enciphers nothing, and recording
// it would read as a choice that had an effect.
func TestWorkersAreNotPassedWithoutTokenization(t *testing.T) {
	t.Setenv("TEST_DSN", "postgres://u:p@h/db")
	c := tokenizingContract()
	c.Tokenization = nil
	c.Extract.TokenizeWorkers = 6

	argv, _, err := extractArgv(c, "/run/extract.manifest.json", "/run", Options{})
	if err != nil {
		t.Fatal(err)
	}
	if got := flagValue(argv, "-tokenize-workers"); got != "" {
		t.Fatalf("workers passed with nothing to tokenize: %q; argv=%v", got, argv)
	}
}

// Bounds, because "more workers is better" is the natural assumption and it is
// wrong here: the read and the write stay serial, and the host has other work.
func TestWorkerCountIsBounded(t *testing.T) {
	t.Setenv("TEST_DSN", "postgres://u:p@h/db")
	for _, n := range []int{-1, 65, 1000} {
		c := tokenizingContract()
		c.Extract.TokenizeWorkers = n
		err := c.Validate()
		if err == nil {
			t.Fatalf("tokenize_workers=%d accepted", n)
		}
		if !strings.Contains(err.Error(), "tokenize_workers") {
			t.Errorf("tokenize_workers=%d: error should name the field: %v", n, err)
		}
	}
	for _, n := range []int{0, 1, 4, 64} {
		c := tokenizingContract()
		c.Extract.TokenizeWorkers = n
		if err := c.Validate(); err != nil {
			t.Errorf("tokenize_workers=%d rejected: %v", n, err)
		}
	}
}

func tokenizingContract() *contract.Contract {
	c := testContract(contract.FlowDirectIngest, "/land/input.parquet")
	c.Source = contract.Source{
		Kind: "sql", Engine: "postgres", DSNRef: "env:TEST_DSN", Table: "CUSTOMER",
	}
	c.Transfer = nil
	c.Schema.Fields = append(c.Schema.Fields,
		contract.Field{Name: "SIN", Type: "string", Nullable: true})
	c.Tokenization = &contract.Tokenization{
		Vault:      "vault-prod",
		FailPolicy: "closed",
		Columns: []contract.TokenColumn{
			{Name: "SIN", Class: contract.ClassPII, Mode: contract.ModeFPE,
				TweakScope: contract.ScopeColumn},
		},
	}
	return c
}
