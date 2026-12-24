// Copyright 2026 Xogta Technologies Limited
// SPDX-License-Identifier: BUSL-1.1
// Licensed under the Business Source License 1.1; see LICENSE at the repository root.

// Package aws implements the xogtatech artio-ship Provider for Amazon S3.
package aws

import (
	"fmt"
	"os"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

// AWSProvider implements provider.Provider for Amazon S3.
type AWSProvider struct{}

func (p *AWSProvider) Name() provider.Name { return provider.AWS }

func (p *AWSProvider) VaultFields(auth provider.AuthMethod, prefix string) []string {
	switch auth {
	case provider.AuthAWSAccessKey:
		fields := []string{
			prefix + "aws_access_key_id",
			prefix + "aws_secret_access_key",
		}
		// Session token is optional (STS temporary credentials)
		return append(fields, prefix+"aws_session_token")
	case provider.AuthAWSRole:
		// Instance role — no Vault credentials needed
		return nil
	default:
		return nil
	}
}

func (p *AWSProvider) BuildCredentials(
	data map[string]any,
	auth provider.AuthMethod,
	prefix string,
) (*provider.Credentials, error) {
	creds := &provider.Credentials{
		Provider: provider.AWS,
		Auth:     auth,
	}
	if auth == provider.AuthAWSRole {
		// IAM role — credentials come from instance metadata, not Vault
		return creds, nil
	}
	var err error
	creds.AccessKeyID, err = provider.RequireField(data, prefix+"aws_access_key_id")
	if err != nil {
		return nil, err
	}
	creds.SecretAccessKey, err = provider.RequireField(data, prefix+"aws_secret_access_key")
	if err != nil {
		return nil, err
	}
	// Session token is optional
	creds.SessionToken = provider.OptionalField(data, prefix+"aws_session_token")
	return creds, nil
}

// BuildDestURL builds an S3 URL in rclone format, :s3:<bucket>/<path>. The
// leading colon is a remote made from the environment: a plain s3: names a
// section of a configuration file, and artio-ship gives rclone none.
// rclone handles the HTTPS transport — the URL scheme is its own abstraction.
func (p *AWSProvider) BuildDestURL(
	creds *provider.Credentials,
	bucket, destPath string,
) (*provider.DestURL, error) {
	if bucket == "" {
		return nil, fmt.Errorf("aws: --bucket is required")
	}
	clean := strings.Trim(destPath, "/")
	dest := ":s3:" + bucket
	if clean != "" {
		dest += "/" + clean
	}
	return &provider.DestURL{Full: dest, Safe: dest}, nil
}

// BuildManifestURL builds the S3 URL for the manifest trigger file.
func (p *AWSProvider) BuildManifestURL(
	creds *provider.Credentials,
	bucket, manifestKey string,
) (*provider.DestURL, error) {
	url := fmt.Sprintf(":s3:%s/_manifests/%s", bucket, manifestKey)
	return &provider.DestURL{Full: url, Safe: url}, nil
}

// Env injects AWS credentials as standard environment variables, which rclone
// reads when env_auth is set.
func (p *AWSProvider) Env(creds *provider.Credentials) []string {
	env := []string{"RCLONE_S3_ENV_AUTH=true", "RCLONE_S3_PROVIDER=AWS"}
	if creds.Auth == provider.AuthAWSRole {
		// The ambient chain: what names a web identity, a container role or a
		// profile is in AWS_*; an instance profile needs none of it.
		for _, e := range os.Environ() {
			if strings.HasPrefix(e, "AWS_") {
				env = append(env, e)
			}
		}
		return env
	}
	env = append(env,
		"AWS_ACCESS_KEY_ID="+string(creds.AccessKeyID),
		"AWS_SECRET_ACCESS_KEY="+string(creds.SecretAccessKey),
	)
	if len(creds.SessionToken) > 0 {
		env = append(env, "AWS_SESSION_TOKEN="+string(creds.SessionToken))
	}
	return env
}

func (p *AWSProvider) ValidateConfig(cfg provider.ProviderConfig) error {
	if cfg.Bucket == "" {
		return fmt.Errorf("aws: --bucket is required (S3 bucket name)")
	}
	switch cfg.AuthMethod {
	case provider.AuthAWSAccessKey, provider.AuthAWSRole:
		return nil
	default:
		return fmt.Errorf("aws: --auth-method must be access_key or iam_role")
	}
}

func init() {
	provider.Register(provider.AWS, func() provider.Provider {
		return &AWSProvider{}
	})
}
