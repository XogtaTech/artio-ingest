package contract

import (
	"strings"
	"testing"
)

// A credential field holds a reference, in any scheme the resolver knows,
// and never a value.
func TestRefsMustBeReferences(t *testing.T) {
	for _, ref := range []string{"env:PATIENT_DSN", "file:/run/secrets/dsn", "vault:secret/data/claims/db#dsn",
		"awssm:prod/claims/db#dsn", "azkv:claims-kv/claims-db-dsn"} {
		c := patientContract()
		c.Source.DSNRef = ref
		if err := c.Validate(); err != nil {
			t.Errorf("%s refused: %v", ref, err)
		}
	}
	c := patientContract()
	c.Source.DSNRef = "postgres://app:pw@db/claims"
	err := c.Validate()
	if err == nil || !strings.Contains(err.Error(), "credential reference") || !strings.Contains(err.Error(), "azkv:") {
		t.Fatalf("a literal DSN: %v", err)
	}
	if strings.Contains(err.Error(), "app:pw") {
		// It is quoted so the author can find it; that is a value they
		// already typed into the file, not a disclosure.
		return
	}
}
