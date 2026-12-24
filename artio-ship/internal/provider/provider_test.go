package provider_test

import (
	"strings"
	"testing"
	"time"

	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider/aws"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider/azure"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider/gcs"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider/s3compat"
)

// ── Factory ───────────────────────────────────────────────────────────────────

func TestNewProvider_AllRegistered(t *testing.T) {
	for _, name := range []provider.Name{
		provider.Azure, provider.AWS, provider.GCS, provider.S3Compat,
	} {
		p, err := provider.NewProvider(name)
		if err != nil {
			t.Errorf("NewProvider(%q) error: %v", name, err)
		}
		if p.Name() != name {
			t.Errorf("provider Name() = %q, want %q", p.Name(), name)
		}
	}
}

func TestNewProvider_Unknown(t *testing.T) {
	_, err := provider.NewProvider("oracle-cloud")
	if err == nil {
		t.Error("expected error for unknown provider")
	}
}

// ── Credentials zeroing ───────────────────────────────────────────────────────

func TestCredentials_ZeroAllFields(t *testing.T) {
	creds := &provider.Credentials{
		Provider:              provider.Azure,
		SASToken:              []byte("?sv=SUPERSECRET"),
		SPClientSecret:        []byte("sp-secret"),
		AccessKeyID:           []byte("AKID"),
		SecretAccessKey:       []byte("secret"),
		GCSServiceAccountJSON: []byte(`{"key":"secret"}`),
	}
	creds.Zero()
	for _, b := range [][]byte{
		creds.SASToken, creds.SPClientSecret,
		creds.AccessKeyID, creds.SecretAccessKey,
		creds.GCSServiceAccountJSON,
	} {
		for i, v := range b {
			if v != 0 {
				t.Errorf("byte[%d] not zeroed after Zero()", i)
			}
		}
	}
	if !creds.IsZeroed() {
		t.Error("IsZeroed() should return true after Zero()")
	}
}

func TestCredentials_ZeroIdempotent(t *testing.T) {
	creds := &provider.Credentials{SASToken: []byte("x")}
	creds.Zero()
	creds.Zero() // must not panic
}

func TestCredentials_StringNoLeakage(t *testing.T) {
	creds := &provider.Credentials{
		Provider: provider.Azure,
		SASToken: []byte("?sv=SUPERSECRET"),
	}
	s := creds.String()
	if strings.Contains(s, "SUPERSECRET") {
		t.Errorf("String() leaked credential: %s", s)
	}
}

// ── Azure provider ────────────────────────────────────────────────────────────

func TestAzure_BuildDestURL_SAS(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{
		Provider: provider.Azure,
		Auth:     provider.AuthAzureSAS,
		SASToken: []byte("?sv=2024-01-01"),
	}
	url, err := p.BuildDestURL(creds, "myaccount/raw", "/landing/2024")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if !strings.HasPrefix(url.Full, "https://myaccount.dfs.core.windows.net/raw/landing/2024") {
		t.Errorf("unexpected URL: %s", url.Full)
	}
	if !strings.Contains(url.Full, "?sv=2024-01-01") {
		t.Errorf("SAS token missing from URL: %s", url.Full)
	}
	if strings.Contains(url.Safe, "sv=2024-01-01") {
		t.Errorf("SAS token should be redacted in Safe URL: %s", url.Safe)
	}
}

func TestAzure_BuildDestURL_SP_NoSAS(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{
		Provider:       provider.Azure,
		Auth:           provider.AuthAzureServicePrincipal,
		SPClientSecret: []byte("secret"),
	}
	url, err := p.BuildDestURL(creds, "myaccount/raw", "/landing")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if strings.Contains(url.Full, "sv=") {
		t.Errorf("SAS should not appear in SP URL: %s", url.Full)
	}
}

func TestAzure_BuildDestURL_InvalidBucket(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{Auth: provider.AuthAzureSAS}
	_, err := p.BuildDestURL(creds, "no-slash-bucket", "/path")
	if err == nil {
		t.Error("expected error for bucket without slash")
	}
}

func TestAzure_BuildManifestURL_ContainsManifestsPrefix(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{
		Auth:     provider.AuthAzureSAS,
		SASToken: []byte("?sv=x"),
	}
	url, err := p.BuildManifestURL(creds, "myaccount/raw", "manifest_job123.json")
	if err != nil {
		t.Fatalf("BuildManifestURL: %v", err)
	}
	if !strings.Contains(url.Full, "_manifests") {
		t.Errorf("manifest URL missing _manifests prefix: %s", url.Full)
	}
	if !strings.Contains(url.Full, "manifest_job123.json") {
		t.Errorf("manifest filename missing: %s", url.Full)
	}
}

func TestAzure_Env_SP_InjectsSecret(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{
		Auth:           provider.AuthAzureServicePrincipal,
		SPClientSecret: []byte("my-sp-secret"),
	}
	env := p.Env(creds)
	found := false
	for _, e := range env {
		if strings.HasPrefix(e, "AZCOPY_SPA_CLIENT_SECRET=") {
			found = true
			if !strings.Contains(e, "my-sp-secret") {
				t.Error("SP secret not injected correctly")
			}
		}
	}
	if !found {
		t.Error("AZCOPY_SPA_CLIENT_SECRET not in env")
	}
}

func TestAzure_Env_SAS_NoEnvVars(t *testing.T) {
	p := &azure.AzureProvider{}
	creds := &provider.Credentials{Auth: provider.AuthAzureSAS, SASToken: []byte("?sv=x")}
	env := p.Env(creds)
	if len(env) != 0 {
		t.Errorf("SAS auth should produce no env vars, got: %v", env)
	}
}

func TestAzure_VaultFields_SAS(t *testing.T) {
	p := &azure.AzureProvider{}
	fields := p.VaultFields(provider.AuthAzureSAS, "")
	if len(fields) != 1 || fields[0] != "sas_token" {
		t.Errorf("unexpected fields for SAS: %v", fields)
	}
}

func TestAzure_VaultFields_SP(t *testing.T) {
	p := &azure.AzureProvider{}
	fields := p.VaultFields(provider.AuthAzureServicePrincipal, "prod_")
	if len(fields) != 3 {
		t.Errorf("expected 3 SP fields, got %d: %v", len(fields), fields)
	}
	for _, f := range fields {
		if !strings.HasPrefix(f, "prod_") {
			t.Errorf("field %q missing prefix", f)
		}
	}
}

func TestAzure_BuildCredentials_SAS(t *testing.T) {
	p := &azure.AzureProvider{}
	data := map[string]any{"sas_token": "?sv=2024-mock"}
	creds, err := p.BuildCredentials(data, provider.AuthAzureSAS, "")
	if err != nil {
		t.Fatalf("BuildCredentials: %v", err)
	}
	defer creds.Zero()
	if string(creds.SASToken) != "?sv=2024-mock" {
		t.Errorf("unexpected SAS token: %s", creds.SASToken)
	}
}

func TestAzure_BuildCredentials_SP_MissingField(t *testing.T) {
	p := &azure.AzureProvider{}
	data := map[string]any{
		"sp_tenant_id": "tenant",
		// sp_client_id and sp_client_secret missing
	}
	_, err := p.BuildCredentials(data, provider.AuthAzureServicePrincipal, "")
	if err == nil {
		t.Error("expected error for missing SP fields")
	}
}

func TestAzure_ValidateConfig_InvalidBucket(t *testing.T) {
	p := &azure.AzureProvider{}
	err := p.ValidateConfig(provider.ProviderConfig{
		Bucket:     "nobucket",
		AuthMethod: provider.AuthAzureSAS,
	})
	if err == nil {
		t.Error("expected error for bucket without account/container format")
	}
}

// ── AWS provider ──────────────────────────────────────────────────────────────

func TestAWS_BuildDestURL(t *testing.T) {
	p := &aws.AWSProvider{}
	creds := &provider.Credentials{Auth: provider.AuthAWSAccessKey}
	url, err := p.BuildDestURL(creds, "my-bucket", "/prefix/2024")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if url.Full != ":s3:my-bucket/prefix/2024" {
		t.Errorf("unexpected URL: %s", url.Full)
	}
}

func TestAWS_BuildDestURL_EmptyPath(t *testing.T) {
	p := &aws.AWSProvider{}
	creds := &provider.Credentials{Auth: provider.AuthAWSAccessKey}
	url, err := p.BuildDestURL(creds, "my-bucket", "")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if url.Full != ":s3:my-bucket" {
		t.Errorf("unexpected URL: %s", url.Full)
	}
}

func TestAWS_Env_InjectsCredentials(t *testing.T) {
	p := &aws.AWSProvider{}
	creds := &provider.Credentials{
		Auth:            provider.AuthAWSAccessKey,
		AccessKeyID:     []byte("AKIAIOSFODNN7EXAMPLE"),
		SecretAccessKey: []byte("wJalrXUtnFEMI/K7MDENG"),
	}
	env := p.Env(creds)
	hasKey, hasSecret := false, false
	for _, e := range env {
		if strings.HasPrefix(e, "AWS_ACCESS_KEY_ID=") {
			hasKey = true
		}
		if strings.HasPrefix(e, "AWS_SECRET_ACCESS_KEY=") {
			hasSecret = true
		}
	}
	if !hasKey || !hasSecret {
		t.Errorf("missing AWS credentials in env: %v", env)
	}
}

// A role's credentials come from the host: rclone is told to look, and is given
// what names a web identity or a container role.
func TestAWS_Env_IAMRole_AmbientChain(t *testing.T) {
	t.Setenv("AWS_ROLE_ARN", "arn:aws:iam::1:role/r")
	env := strings.Join((&aws.AWSProvider{}).Env(&provider.Credentials{Auth: provider.AuthAWSRole}), "\n")
	for _, want := range []string{"RCLONE_S3_ENV_AUTH=true", "AWS_ROLE_ARN=arn:aws:iam::1:role/r"} {
		if !strings.Contains(env, want) {
			t.Errorf("missing %s in %s", want, env)
		}
	}
}

// rclone reads AWS_* only with env_auth; without it every request is anonymous.
func TestS3FamilyEnvTurnsEnvAuthOn(t *testing.T) {
	for name, env := range map[string][]string{
		"aws":      (&aws.AWSProvider{}).Env(&provider.Credentials{Auth: provider.AuthAWSAccessKey}),
		"s3compat": (&s3compat.S3CompatProvider{}).Env(&provider.Credentials{}),
		"gcs hmac": (&gcs.GCSProvider{}).Env(&provider.Credentials{Auth: provider.AuthGCSHMAC}),
	} {
		if !strings.Contains(strings.Join(env, "\n"), "RCLONE_S3_ENV_AUTH=true") {
			t.Errorf("%s: %v", name, env)
		}
	}
}

// A service account goes through rclone's gcs backend, its JSON in the
// environment and in no file.
func TestGCS_ServiceAccount(t *testing.T) {
	p := &gcs.GCSProvider{}
	creds := &provider.Credentials{Auth: provider.AuthGCSServiceAccount, GCSServiceAccountJSON: []byte("{}")}
	u, err := p.BuildDestURL(creds, "b", "/d")
	if err != nil || u.Full != ":gcs:b/d" {
		t.Errorf("url %v, err %v", u, err)
	}
	if env := p.Env(creds); len(env) != 1 || env[0] != "RCLONE_GCS_SERVICE_ACCOUNT_CREDENTIALS={}" {
		t.Errorf("env %v", env)
	}
}

func TestSelects(t *testing.T) {
	day := func(s string) time.Time {
		v, err := provider.ParseTime(s)
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	for _, c := range []struct {
		name string
		o    *provider.CopyOptions
		rel  string
		mod  string
		want bool
	}{
		{"no options", nil, "a/b.csv", "2026-01-02", true},
		{"second pattern of a list", &provider.CopyOptions{Recursive: true, IncludePattern: "*.orc; *.csv"}, "a/b.csv", "2026-01-02", true},
		{"no pattern matches", &provider.CopyOptions{Recursive: true, IncludePattern: "*.orc"}, "a/b.csv", "2026-01-02", false},
		{"exclude wins", &provider.CopyOptions{Recursive: true, IncludePattern: "*.csv", ExcludePattern: "b*"}, "a/b.csv", "2026-01-02", false},
		{"not recursive", &provider.CopyOptions{}, "a/b.csv", "2026-01-02", false},
		{"before the window", &provider.CopyOptions{IncludeAfter: "2026-01-03"}, "b", "2026-01-02", false},
		{"on its first instant", &provider.CopyOptions{IncludeAfter: "2026-01-03"}, "b", "2026-01-03", true},
		{"after the window", &provider.CopyOptions{IncludeBefore: "2026-01-01T00:00:00Z"}, "b", "2026-01-03", false},
	} {
		if got := c.o.Selects(c.rel, day(c.mod)); got != c.want {
			t.Errorf("%s: %v", c.name, got)
		}
	}
}

func TestAWS_VaultFields_IAMRole_Empty(t *testing.T) {
	p := &aws.AWSProvider{}
	if fields := p.VaultFields(provider.AuthAWSRole, ""); len(fields) != 0 {
		t.Errorf("IAM role should have no Vault fields, got: %v", fields)
	}
}

func TestAWS_BuildCredentials_WithSessionToken(t *testing.T) {
	p := &aws.AWSProvider{}
	data := map[string]any{
		"aws_access_key_id":     "AKID",
		"aws_secret_access_key": "SECRET",
		"aws_session_token":     "TOKEN",
	}
	creds, err := p.BuildCredentials(data, provider.AuthAWSAccessKey, "")
	if err != nil {
		t.Fatalf("BuildCredentials: %v", err)
	}
	defer creds.Zero()
	if string(creds.SessionToken) != "TOKEN" {
		t.Errorf("session token not set: %s", creds.SessionToken)
	}
}

// ── GCS provider ──────────────────────────────────────────────────────────────

func TestGCS_BuildDestURL(t *testing.T) {
	p := &gcs.GCSProvider{}
	creds := &provider.Credentials{Auth: provider.AuthGCSHMAC}
	url, err := p.BuildDestURL(creds, "my-gcs-bucket", "/data/2024")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if url.Full != ":s3:my-gcs-bucket/data/2024" {
		t.Errorf("unexpected URL: %s", url.Full)
	}
}

func TestGCS_Env_HMAC(t *testing.T) {
	p := &gcs.GCSProvider{}
	creds := &provider.Credentials{
		Auth:               provider.AuthGCSHMAC,
		GCSAccessKeyID:     []byte("GOOG1EXAMPLE"),
		GCSSecretAccessKey: []byte("gcs-secret"),
	}
	env := p.Env(creds)
	hasKey, hasSecret := false, false
	for _, e := range env {
		if strings.HasPrefix(e, "AWS_ACCESS_KEY_ID=") {
			hasKey = true
		}
		if strings.HasPrefix(e, "AWS_SECRET_ACCESS_KEY=") {
			hasSecret = true
		}
	}
	if !hasKey || !hasSecret {
		t.Errorf("missing GCS HMAC credentials in env: %v", env)
	}
}

func TestGCS_BuildCredentials_HMAC(t *testing.T) {
	p := &gcs.GCSProvider{}
	data := map[string]any{
		"gcs_access_key_id":     "GOOG1ID",
		"gcs_secret_access_key": "GCS_SECRET",
	}
	creds, err := p.BuildCredentials(data, provider.AuthGCSHMAC, "")
	if err != nil {
		t.Fatalf("BuildCredentials: %v", err)
	}
	defer creds.Zero()
	if string(creds.GCSAccessKeyID) != "GOOG1ID" {
		t.Errorf("GCSAccessKeyID not set: %s", creds.GCSAccessKeyID)
	}
}

// ── S3Compat provider ─────────────────────────────────────────────────────────

func TestS3Compat_BuildDestURL(t *testing.T) {
	p := &s3compat.S3CompatProvider{}
	creds := &provider.Credentials{Auth: provider.AuthAWSAccessKey, Endpoint: "https://minio.internal:9000"}
	url, err := p.BuildDestURL(creds, "my-minio-bucket", "/landing")
	if err != nil {
		t.Fatalf("BuildDestURL: %v", err)
	}
	if !strings.HasPrefix(url.Full, ":s3:my-minio-bucket") {
		t.Errorf("unexpected URL: %s", url.Full)
	}
}

func TestS3Compat_Env_InjectsEndpoint(t *testing.T) {
	p := &s3compat.S3CompatProvider{}
	creds := &provider.Credentials{
		Auth:            provider.AuthAWSAccessKey,
		AccessKeyID:     []byte("minioadmin"),
		SecretAccessKey: []byte("minioadmin"),
		Endpoint:        "https://minio.internal:9000",
	}
	env := p.Env(creds)
	hasEndpoint := false
	for _, e := range env {
		if strings.HasPrefix(e, "RCLONE_S3_ENDPOINT=") {
			hasEndpoint = true
			if !strings.Contains(e, "minio.internal") {
				t.Error("endpoint value incorrect")
			}
		}
	}
	if !hasEndpoint {
		t.Errorf("RCLONE_S3_ENDPOINT not in env: %v", env)
	}
}

func TestS3Compat_Env_PathStyleEnabled(t *testing.T) {
	p := &s3compat.S3CompatProvider{}
	creds := &provider.Credentials{
		Auth:     provider.AuthAWSAccessKey,
		Endpoint: "https://minio.internal:9000",
	}
	env := p.Env(creds)
	found := false
	for _, e := range env {
		if e == "RCLONE_S3_FORCE_PATH_STYLE=true" {
			found = true
		}
	}
	if !found {
		t.Errorf("path-style not forced for S3-compat: %v", env)
	}
}

func TestS3Compat_ValidateConfig_MissingEndpoint(t *testing.T) {
	p := &s3compat.S3CompatProvider{}
	err := p.ValidateConfig(provider.ProviderConfig{
		Bucket:   "my-bucket",
		Endpoint: "",
	})
	if err == nil {
		t.Error("expected error for missing endpoint")
	}
}

// ── RequireField / OptionalField ──────────────────────────────────────────────

func TestRequireField_Present(t *testing.T) {
	data := map[string]any{"key": "value"}
	b, err := provider.RequireField(data, "key")
	if err != nil {
		t.Fatalf("RequireField: %v", err)
	}
	if string(b) != "value" {
		t.Errorf("got %q, want %q", b, "value")
	}
}

func TestRequireField_Missing(t *testing.T) {
	_, err := provider.RequireField(map[string]any{}, "missing_key")
	if err == nil {
		t.Error("expected error for missing field")
	}
	if !strings.Contains(err.Error(), "missing_key") {
		t.Errorf("error should name the missing field: %v", err)
	}
}

func TestOptionalField_Present(t *testing.T) {
	data := map[string]any{"key": "value"}
	b := provider.OptionalField(data, "key")
	if string(b) != "value" {
		t.Errorf("got %q, want %q", b, "value")
	}
}

func TestOptionalField_Absent(t *testing.T) {
	b := provider.OptionalField(map[string]any{}, "missing")
	if b != nil {
		t.Errorf("absent field should return nil, got %v", b)
	}
}
