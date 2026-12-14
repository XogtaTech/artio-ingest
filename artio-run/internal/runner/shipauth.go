package runner

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// How a contract's transfer.auth_ref reaches artio-ship.
//
// A vault: reference to a whole secret (no #key) is passed as
// --vault-secret-path and read by artio-ship's own Vault client, which builds
// the provider's credentials from the secret's fields. Every other reference
// (env:, file:, awssm:, azkv:, and vault:...#key) is resolved here and handed
// over as CLOUDCOPY_AUTH, which reaches artio-ship as CLOUDCOPY_AUTH_FILE
// (secretFileEnv). artio-ship reads it as the same credential set a Vault
// secret holds: a JSON object of the provider's fields, or for azure a bare
// SAS token.

// vaultPassthrough reports whether ref is read by artio-ship's own Vault
// client rather than resolved here.
func vaultPassthrough(ref string) bool {
	return strings.HasPrefix(ref, "vault:") && !strings.Contains(ref, "#")
}

// checkTransferAuth refuses a resolved auth_ref that artio-ship could not
// turn into a credential, so that the run stops before the extract instead of
// at the transfer. It never repeats the value.
func checkTransferAuth(t *contract.Transfer, value string) error {
	v := strings.TrimSpace(value)
	if v == "" {
		return fmt.Errorf("transfer.auth_ref %s resolved to an empty value", t.AuthRef)
	}
	if !strings.HasPrefix(v, "{") {
		if t.Provider == "azure" {
			return nil // a bare value is the SAS token
		}
		return fmt.Errorf("transfer.auth_ref %s does not resolve to a credential set artio-ship can use: "+
			"for provider %s it must be a JSON object of the fields a Vault secret holds "+
			"(s3compat: s3_access_key_id, s3_secret_access_key, s3_endpoint; aws: aws_access_key_id, "+
			"aws_secret_access_key; gcs: gcs_access_key_id and gcs_secret_access_key, or "+
			"gcs_service_account_json); only for azure may it be a bare SAS token",
			t.AuthRef, t.Provider)
	}
	var set map[string]any
	if err := json.Unmarshal([]byte(v), &set); err != nil || set == nil {
		return fmt.Errorf("transfer.auth_ref %s resolves to a value that is not a JSON object", t.AuthRef)
	}
	for k, x := range set {
		if _, ok := x.(string); !ok && x != nil {
			return fmt.Errorf("transfer.auth_ref %s: field %q is not a string", t.AuthRef, k)
		}
	}
	return nil
}

// preflightTransfer resolves the transfer credential before anything runs,
// and refuses one artio-ship could not use.
func preflightTransfer(c *contract.Contract) error {
	if c.Transfer == nil || c.Transfer.AuthRef == "" || vaultPassthrough(c.Transfer.AuthRef) {
		return nil
	}
	switch c.Flow() {
	case contract.FlowExtractTransferIngest, contract.FlowTransferIngest:
	default:
		return nil
	}
	v, err := contract.ResolveSecret(context.Background(), c.Transfer.AuthRef)
	if err != nil {
		return err
	}
	return checkTransferAuth(c.Transfer, v.Value)
}
