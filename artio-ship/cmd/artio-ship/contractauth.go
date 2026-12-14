// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// authEnv is how artio-run hands artio-ship a contract's transfer.auth_ref
// when the reference is not a whole Vault secret artio-ship can read for
// itself: resolved by artio-run, written to an owner-only file, and named by
// CLOUDCOPY_AUTH_FILE.
//
// The value is the same credential set a Vault secret holds for this provider
// (README, "Vault secret structure"), as a JSON object:
//
//	{"s3_access_key_id": "...", "s3_secret_access_key": "...", "s3_endpoint": "https://..."}
//
// For azure a bare value is also accepted and is the SAS token, which is what
// a reference to a single field (vault:...#sas_token, a file holding the token)
// resolves to. Two non-secret keys may ride along: auth_method, used when
// --auth-method is not given, and region, used when --region is not.
const authEnv = "CLOUDCOPY_AUTH"

// Keys of the credential set that configure rather than authenticate.
const (
	setAuthMethod = "auth_method"
	setRegion     = "region"
)

// contractCredentials reads CLOUDCOPY_AUTH, when it is set, as every Artio
// secret is read (secretenv: from CLOUDCOPY_AUTH_FILE, and from the plain
// variable only under --allow-env-secrets or ARTIO_ALLOW_ENV_SECRETS=1), and
// makes it this run's credential source in place of Vault. authMethodGiven
// and regionGiven say whether those flags were on the command line, which
// wins over the set.
//
// Nothing here logs or returns the value: errors name the variable and the
// fields, never what they hold.
func contractCredentials(cfg *config.Config, authMethodGiven, regionGiven bool) error {
	if !secretenv.Set(authEnv) {
		return nil
	}
	if cfg.VaultSecretPath != "" || cfg.BypassVault {
		return fmt.Errorf("%s (or %s%s) is set together with --vault-secret-path or --bypass-vault: "+
			"give one source of credentials", authEnv, authEnv, secretenv.FileSuffix)
	}
	raw, err := secretenv.Get(authEnv)
	if err != nil {
		return err
	}
	set, err := parseCredentialSet(raw, cfg.Provider)
	if err != nil {
		return err
	}
	if !authMethodGiven {
		if m := stringField(set, setAuthMethod); m != "" {
			cfg.AuthMethod = provider.AuthMethod(m)
		} else if m := inferAuthMethod(cfg.Provider, set, cfg.VaultSecretKeyPrefix); m != "" {
			cfg.AuthMethod = m
		}
	}
	if !regionGiven && cfg.Region == "" {
		cfg.Region = stringField(set, setRegion)
	}
	// The endpoint is configuration, not a secret, and the s3compat checks
	// want it before any credential is built. --endpoint wins.
	if cfg.Provider == provider.S3Compat && cfg.Endpoint == "" {
		cfg.Endpoint = stringField(set, cfg.VaultSecretKeyPrefix+"s3_endpoint")
	}
	cfg.CredentialSet = set
	return nil
}

// errNotASet is deliberately free of the value and of the JSON decoder's
// message, which quotes the character it stopped at.
var errNotASet = errors.New(authEnv + " is not a JSON object of credential fields " +
	"(the fields a Vault secret holds for this provider; see artio-ship's README); " +
	"only for azure may it be a bare SAS token")

// parseCredentialSet turns the value of CLOUDCOPY_AUTH into the field map a
// provider builds credentials from.
func parseCredentialSet(raw string, prov provider.Name) (map[string]any, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil, fmt.Errorf("%s is empty", authEnv)
	}
	if !strings.HasPrefix(raw, "{") {
		if prov == provider.Azure {
			return map[string]any{"sas_token": raw}, nil
		}
		return nil, errNotASet
	}
	var set map[string]any
	if err := json.Unmarshal([]byte(raw), &set); err != nil || set == nil {
		return nil, errNotASet
	}
	for k, v := range set {
		if _, ok := v.(string); !ok && v != nil {
			return nil, fmt.Errorf("%s: field %q is not a string", authEnv, k)
		}
	}
	return set, nil
}

// inferAuthMethod picks the auth method a credential set was written for,
// from the fields it carries, for a run that did not name one. artio-run has
// no auth method to pass: a contract names a provider and a reference.
func inferAuthMethod(prov provider.Name, set map[string]any, prefix string) provider.AuthMethod {
	has := func(f string) bool { return stringField(set, prefix+f) != "" }
	switch prov {
	case provider.Azure:
		if has("sas_token") {
			return provider.AuthAzureSAS
		}
		if has("sp_client_secret") {
			return provider.AuthAzureServicePrincipal
		}
	case provider.AWS:
		if has("aws_access_key_id") {
			return provider.AuthAWSAccessKey
		}
	case provider.S3Compat:
		return provider.AuthAWSAccessKey // not checked; the fields are s3_*
	case provider.GCS:
		if has("gcs_service_account_json") {
			return provider.AuthGCSServiceAccount
		}
		if has("gcs_access_key_id") {
			return provider.AuthGCSHMAC
		}
	}
	return ""
}

func stringField(set map[string]any, k string) string {
	s, _ := set[k].(string)
	return strings.TrimSpace(s)
}
