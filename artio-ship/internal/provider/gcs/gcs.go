// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Package gcs implements the xogtatech artio-ship Provider for
// Google Cloud Storage.
package gcs

import (
	"fmt"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// GCSProvider implements provider.Provider for Google Cloud Storage.
type GCSProvider struct{}

func (p *GCSProvider) Name() provider.Name { return provider.GCS }

func (p *GCSProvider) VaultFields(auth provider.AuthMethod, prefix string) []string {
	switch auth {
	case provider.AuthGCSHMAC:
		return []string{
			prefix + "gcs_access_key_id",
			prefix + "gcs_secret_access_key",
		}
	case provider.AuthGCSServiceAccount:
		return []string{prefix + "gcs_service_account_json"}
	default:
		return nil
	}
}

func (p *GCSProvider) BuildCredentials(
	data map[string]any,
	auth provider.AuthMethod,
	prefix string,
) (*provider.Credentials, error) {
	creds := &provider.Credentials{
		Provider: provider.GCS,
		Auth:     auth,
	}
	var err error
	switch auth {
	case provider.AuthGCSHMAC:
		creds.GCSAccessKeyID, err = provider.RequireField(data, prefix+"gcs_access_key_id")
		if err != nil {
			return nil, err
		}
		creds.GCSSecretAccessKey, err = provider.RequireField(data, prefix+"gcs_secret_access_key")
		if err != nil {
			return nil, err
		}
	case provider.AuthGCSServiceAccount:
		creds.GCSServiceAccountJSON, err = provider.RequireField(data,
			prefix+"gcs_service_account_json")
		if err != nil {
			return nil, err
		}
	default:
		return nil, fmt.Errorf("gcs: unsupported auth method %q", auth)
	}
	return creds, nil
}

// remote is the rclone remote for these credentials, made from the environment
// (see Env). HMAC keys are for GCS's S3-compatible API, which rclone reaches
// through its s3 backend; its gcs backend takes a service account.
func remote(creds *provider.Credentials) string {
	if creds != nil && creds.Auth == provider.AuthGCSHMAC {
		return ":s3:"
	}
	return ":gcs:"
}

// BuildDestURL builds a GCS destination in rclone format.
func (p *GCSProvider) BuildDestURL(
	creds *provider.Credentials,
	bucket, destPath string,
) (*provider.DestURL, error) {
	if bucket == "" {
		return nil, fmt.Errorf("gcs: --bucket is required")
	}
	dest := remote(creds) + bucket
	if clean := strings.Trim(destPath, "/"); clean != "" {
		dest += "/" + clean
	}
	return &provider.DestURL{Full: dest, Safe: dest}, nil
}

func (p *GCSProvider) BuildManifestURL(
	creds *provider.Credentials,
	bucket, manifestKey string,
) (*provider.DestURL, error) {
	url := fmt.Sprintf("%s%s/_manifests/%s", remote(creds), bucket, manifestKey)
	return &provider.DestURL{Full: url, Safe: url}, nil
}

// Env injects GCS credentials for rclone. The service account's JSON goes in
// its environment, as the other providers' secrets do, and never on a command
// line or in a file.
func (p *GCSProvider) Env(creds *provider.Credentials) []string {
	switch creds.Auth {
	case provider.AuthGCSHMAC:
		return []string{
			"AWS_ACCESS_KEY_ID=" + string(creds.GCSAccessKeyID),
			"AWS_SECRET_ACCESS_KEY=" + string(creds.GCSSecretAccessKey),
			"RCLONE_S3_ENV_AUTH=true",
			"RCLONE_S3_PROVIDER=GCS",
			"RCLONE_S3_ENDPOINT=https://storage.googleapis.com",
		}
	case provider.AuthGCSServiceAccount:
		return []string{"RCLONE_GCS_SERVICE_ACCOUNT_CREDENTIALS=" + string(creds.GCSServiceAccountJSON)}
	}
	return nil
}

func (p *GCSProvider) ValidateConfig(cfg provider.ProviderConfig) error {
	if cfg.Bucket == "" {
		return fmt.Errorf("gcs: --bucket is required (GCS bucket name)")
	}
	switch cfg.AuthMethod {
	case provider.AuthGCSHMAC, provider.AuthGCSServiceAccount:
		return nil
	default:
		return fmt.Errorf("gcs: --auth-method must be hmac or service_account")
	}
}

func init() {
	provider.Register(provider.GCS, func() provider.Provider {
		return &GCSProvider{}
	})
}
