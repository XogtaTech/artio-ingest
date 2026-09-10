package secrets

import "testing"

// A vault: reference names a secret, and cannot name the rest of the API.
//
// Every credential in a contract is one of these — source.dsn_ref,
// destination.catalog.props_ref, each mirror's props_ref, transfer.auth_ref —
// and the path in them is pasted straight into a Vault API URL. A contract is
// a file in a repository; Vault policy is written by someone else. So the
// path is input, and until this check existed a contract could send the
// deployment's own Vault token anywhere in the API the policy allowed.
func TestAVaultRefCannotNameTheRestOfTheAPI(t *testing.T) {
	for _, tc := range []struct{ name, ref string }{
		{"parent traversal", "vault:secret/data/../../sys/policy"},
		{"leading traversal", "vault:../sys/policy"},
		{"single dot", "vault:secret/./data/app"},
		{"absolute", "vault:/sys/policy"},
		{"url", "vault:https://attacker.example/v1/secret/data/app"},
		{"query", "vault:secret/data/app?version=7"},
		{"backslash", "vault:secret\\data\\app"},
		{"control character", "vault:secret/data/app\nX-Vault-Token: stolen"},
		{"empty segment", "vault:secret//data/app"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := Parse(tc.ref); err == nil {
				t.Errorf("%q parsed cleanly; a contract chooses this string", tc.ref)
			}
		})
	}
}

// The positive half. A validator that refused everything would satisfy the
// test above and break every contract in the estate.
func TestOrdinaryVaultRefsStillParse(t *testing.T) {
	for _, ref := range []string{
		"vault:secret/data/snook/cloud/aws#CATALOG_PROPS",
		"vault:secret/snook/cloud/aws#CATALOG_PROPS",
		"vault:secret/data/claims-transfer",
		// A dot inside a segment is a name, not navigation.
		"vault:secret/data/my.app/db#dsn",
		// A trailing slash is tolerated; dataPath trims it.
		"vault:secret/data/app/",
	} {
		t.Run(ref, func(t *testing.T) {
			if _, err := Parse(ref); err != nil {
				t.Errorf("%q was refused: %v", ref, err)
			}
		})
	}
}

// The other schemes are untouched: this rule is about Vault's URL, and
// applying it to an environment variable or a file would refuse valid ones.
func TestTheRuleIsScopedToVault(t *testing.T) {
	for _, ref := range []string{"env:PGPASSWORD", "file:/run/secrets/dsn"} {
		if _, err := Parse(ref); err != nil {
			t.Errorf("%q was refused: %v", ref, err)
		}
	}
}
