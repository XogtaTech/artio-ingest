package contract

import (
	"os"
	"strings"
	"testing"
	"time"
)

// A contract must not be able to write a secret into a data column.
//
// This boundary currently holds, and the test exists to keep it holding. The
// reason it holds is worth naming because it is the design that makes the
// difference: Resolve substitutes from an allowlist of four references and
// errors on anything it does not recognise. A denylist, or an os.ExpandEnv
// fallback added later for convenience, would turn a contract — a file anyone
// authoring a pipeline can write — into a way to read the process environment.
//
// An added column takes a value with ${...} references in it, and the obvious
// attack on that is to reference something the process holds rather than
// something the run computed: ${PARQ_DSN} in a constant column would put the
// source credentials in every row of a table, in cleartext, through a file
// anyone with the contract can author.
func TestAnAddedColumnCannotInterpolateASecret(t *testing.T) {
	os.Setenv("PARQ_DSN", "postgres://u:hunter2@db/x")
	os.Setenv("VAULT_TOKEN", "s.decafbad")
	v := RunValues{StartedAt: time.Now(), BusinessDate: "2026-09-09"}

	for _, attempt := range []string{
		"${PARQ_DSN}",
		"${VAULT_TOKEN}",
		"${HOME}",
		"prefix-${PARQ_DSN}-suffix",
		"${run.date}-${PARQ_DSN}",
	} {
		got, err := v.Resolve(attempt)
		if err == nil {
			t.Errorf("%q resolved to %q; a contract must not reach the environment", attempt, got)
			continue
		}
		if strings.Contains(got, "hunter2") || strings.Contains(err.Error(), "hunter2") {
			t.Errorf("%q leaked the secret into the result or the error: %q / %v", attempt, got, err)
		}
	}
	// And the four that are meant to work still do.
	for _, ok := range []string{"${run.date}", "${run.business_date}", "${run.started_at}"} {
		if _, err := v.Resolve(ok); err != nil {
			t.Errorf("%s should resolve: %v", ok, err)
		}
	}
}
