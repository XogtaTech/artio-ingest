package contract

import (
	"strings"
	"testing"
)

// Artio Keyring's encrypt is a contract mode with two required companions: the
// column that says whose value each row carries, and the namespace of that
// identifier. Without them there is no key to encrypt under.
func TestEncryptNeedsASubjectAndRefusesPCI(t *testing.T) {
	ok := func(cols ...TokenColumn) error {
		tk := &Tokenization{Vault: "vault-prod", FailPolicy: "closed", Columns: cols}
		return tk.Validate()
	}
	if err := ok(TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeEncrypt,
		SubjectColumn: "customer_id", SubjectType: "customer", Determinism: "subject"}); err != nil {
		t.Fatalf("a complete encrypt column was refused: %v", err)
	}
	for _, tc := range []struct {
		col  TokenColumn
		want string
	}{
		{TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeEncrypt, SubjectType: "customer"}, "subject_column"},
		{TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeEncrypt, SubjectColumn: "customer_id"}, "subject_type"},
		{TokenColumn{Name: "customer_id", Class: ClassPII, Mode: ModeEncrypt, SubjectColumn: "customer_id", SubjectType: "customer"}, "cannot be the column"},
		{TokenColumn{Name: "card_number", Class: ClassPCI, Mode: ModeEncrypt, SubjectColumn: "customer_id", SubjectType: "customer"}, "pci column takes vault-token"},
		{TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeEncrypt, SubjectColumn: "customer_id", SubjectType: "customer", Determinism: "always"}, "determinism"},
		{TokenColumn{Name: "first_name", Class: ClassPII, Mode: ModeEncrypt, SubjectColumn: "customer_id", SubjectType: "customer", TweakScope: ScopeColumn}, "tweak_scope"},
		{TokenColumn{Name: "ssn", Class: ClassPII, Mode: ModeFPE, TweakScope: ScopeColumn, SubjectColumn: "customer_id"}, "apply to encrypt only"},
	} {
		err := ok(tc.col)
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%+v: got %v, want an error mentioning %q", tc.col, err, tc.want)
		}
	}
}
