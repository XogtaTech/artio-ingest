package tokstage

import (
	"context"
	"strings"
	"testing"
)

// fakeKeyVault records what it was asked to seal, so a test can assert that the
// values travelled and no key was ever requested.
type fakeKeyVault struct {
	subjects    []string
	values      []string
	determinism string
	calls       int
}

func (f *fakeKeyVault) Encrypt(
	_ context.Context, subjects, values []string, determinism string,
) ([]string, error) {
	f.calls++
	f.subjects = append([]string{}, subjects...)
	f.values = append([]string{}, values...)
	f.determinism = determinism
	out := make([]string, len(values))
	for i, v := range values {
		out[i] = "enc:" + strings.ToLower(v)
	}
	return out, nil
}

func encryptStage(t *testing.T, v KeyVault, det string) *Stage {
	t.Helper()
	s, err := New(Options{
		Dataset: "patients", Key: []byte("0123456789abcdef0123456789abcdef"),
		KeyVault: v,
		Columns: []Column{{
			Name: "cust_name", Class: "pii", Mode: ModeEncrypt,
			SubjectColumn: "cust_id", SubjectType: "cust", Determinism: det,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// The values go to the vault, positionally, and the sealed answers come back
// into the rows they came from.
func TestEncryptSendsValuesAndKeepsTheirOrder(t *testing.T) {
	v := &fakeKeyVault{}
	s := encryptStage(t, v, "none")
	got, err := s.ApplyColumnWithSubjects(context.Background(), "cust_name",
		[]string{"SMITH", "JONES", "PATEL"}, []bool{true, true, true},
		[]string{"1", "2", "3"})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"enc:smith", "enc:jones", "enc:patel"}; !equalStrings(got, want) {
		t.Errorf("output = %v, want %v", got, want)
	}
	if !equalStrings(v.values, []string{"SMITH", "JONES", "PATEL"}) {
		t.Errorf("vault received values %v", v.values)
	}
	// Subjects are qualified by their declared type, which is what keeps two
	// estates' identifier spaces apart in one vault.
	if !equalStrings(v.subjects, []string{"cust:1", "cust:2", "cust:3"}) {
		t.Errorf("vault received subjects %v", v.subjects)
	}
}

// A row with no value is not sent. Sealing an empty string would mint a key for
// a person about whom this column says nothing.
func TestEncryptDoesNotSendEmptyValues(t *testing.T) {
	v := &fakeKeyVault{}
	s := encryptStage(t, v, "none")
	got, err := s.ApplyColumnWithSubjects(context.Background(), "cust_name",
		[]string{"SMITH", "", "PATEL"}, []bool{true, true, true},
		[]string{"1", "2", "3"})
	if err != nil {
		t.Fatal(err)
	}
	if !equalStrings(v.values, []string{"SMITH", "PATEL"}) {
		t.Errorf("vault received %v, want the two non-empty values", v.values)
	}
	if got[1] != "" {
		t.Errorf("the empty row came back as %q, want it left alone", got[1])
	}
	if got[0] != "enc:smith" || got[2] != "enc:patel" {
		t.Errorf("sealed values landed in the wrong rows: %v", got)
	}
}

// Determinism is the vault's decision to apply, so it has to reach it.
func TestEncryptPassesDeterminismThrough(t *testing.T) {
	for _, det := range []string{"none", "subject"} {
		v := &fakeKeyVault{}
		s := encryptStage(t, v, det)
		if _, err := s.ApplyColumnWithSubjects(context.Background(), "cust_name",
			[]string{"SMITH"}, []bool{true}, []string{"1"}); err != nil {
			t.Fatal(err)
		}
		if v.determinism != det {
			t.Errorf("vault saw determinism %q, want %q", v.determinism, det)
		}
	}
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
