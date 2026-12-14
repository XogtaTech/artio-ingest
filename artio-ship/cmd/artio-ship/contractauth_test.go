package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/config"
	"github.com/xogtatech/artio-ingest/artio-ship/internal/provider"
)

const s3Set = `{"s3_access_key_id":"AKIDSHIP","s3_secret_access_key":"ship-secret","s3_endpoint":"http://store.example:9000"}`

// strictMode resets the process-wide secretenv mode for one test.
func strictMode(t *testing.T, allow bool) {
	t.Helper()
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	t.Setenv(authEnv, "")
	t.Setenv(authEnv+secretenv.FileSuffix, "")
	if err := secretenv.Configure(allow, false); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = secretenv.Configure(false, false) })
}

func secretFile(t *testing.T, value string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), "auth")
	if err := os.WriteFile(p, []byte(value+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func s3compatConfig() *config.Config {
	cfg := config.DefaultConfig()
	cfg.Provider = provider.S3Compat
	cfg.Bucket, cfg.Source = "landing", "/data"
	return cfg
}

// The file artio-run writes is a credential source of its own: no Vault path,
// no --endpoint and no --auth-method are needed, and the credentials built
// from it are the ones in the file.
func TestContractCredentialsComeFromTheFile(t *testing.T) {
	strictMode(t, false)
	t.Setenv(authEnv+secretenv.FileSuffix, secretFile(t, s3Set))
	cfg := s3compatConfig()
	if err := contractCredentials(cfg, false, false); err != nil {
		t.Fatal(err)
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("a config whose credentials came from %s_FILE does not validate: %v", authEnv, err)
	}
	if cfg.Endpoint != "http://store.example:9000" || cfg.AuthMethod != provider.AuthAWSAccessKey {
		t.Fatalf("endpoint %q auth %q", cfg.Endpoint, cfg.AuthMethod)
	}
	prov, _ := provider.NewProvider(cfg.Provider)
	creds, err := prov.BuildCredentials(cfg.CredentialSet, cfg.AuthMethod, "")
	if err != nil {
		t.Fatal(err)
	}
	if string(creds.AccessKeyID) != "AKIDSHIP" || string(creds.SecretAccessKey) != "ship-secret" {
		t.Fatalf("credentials %v were not the file's", creds)
	}
}

// The plain variable is refused, naming the file variable, unless the
// operator opted in.
func TestContractCredentialsInThePlainVariableAreRefused(t *testing.T) {
	strictMode(t, false)
	t.Setenv(authEnv, s3Set)
	err := contractCredentials(s3compatConfig(), false, false)
	if !errors.Is(err, secretenv.ErrEnvRefused) || !strings.Contains(err.Error(), authEnv+"_FILE") {
		t.Fatalf("err = %v, want a refusal naming %s_FILE", err, authEnv)
	}
	if strings.Contains(err.Error(), "ship-secret") {
		t.Fatalf("the refusal repeats the secret: %v", err)
	}

	strictMode(t, true)
	t.Setenv(authEnv, s3Set)
	cfg := s3compatConfig()
	if err := contractCredentials(cfg, false, false); err != nil || cfg.CredentialSet == nil {
		t.Fatalf("opted in: %v", err)
	}
}

func TestContractCredentialsAndVaultAreOneOrTheOther(t *testing.T) {
	strictMode(t, false)
	t.Setenv(authEnv+secretenv.FileSuffix, secretFile(t, s3Set))
	cfg := s3compatConfig()
	cfg.VaultSecretPath = "secret/data/x"
	if err := contractCredentials(cfg, false, false); err == nil {
		t.Fatal("CLOUDCOPY_AUTH_FILE with --vault-secret-path was accepted")
	}
}

// A value that cannot be a credential set is refused without being repeated:
// the JSON decoder's own message quotes what it stopped at.
func TestContractCredentialsThatAreNotASetAreRefused(t *testing.T) {
	for _, raw := range []string{"just-a-secret-key", `{"s3_access_key_id": broken-secret`, `{"n": 1}`} {
		_, err := parseCredentialSet(raw, provider.S3Compat)
		if err == nil {
			t.Fatalf("%q accepted", raw)
		}
		if strings.Contains(err.Error(), "secret-key") || strings.Contains(err.Error(), "broken") {
			t.Fatalf("the error repeats the value: %v", err)
		}
	}
	// For azure a bare value is the SAS token.
	set, err := parseCredentialSet("?sv=2024&sig=x", provider.Azure)
	if err != nil || set["sas_token"] != "?sv=2024&sig=x" {
		t.Fatalf("azure bare token: %v %v", set, err)
	}
}

func TestContractCredentialsNameTheirAuthMethod(t *testing.T) {
	strictMode(t, false)
	for _, tc := range []struct {
		prov  provider.Name
		set   string
		given bool
		want  provider.AuthMethod
	}{
		{provider.AWS, `{"aws_access_key_id":"a","aws_secret_access_key":"b"}`, false, provider.AuthAWSAccessKey},
		{provider.Azure, `{"sp_tenant_id":"t","sp_client_id":"c","sp_client_secret":"s"}`, false, provider.AuthAzureServicePrincipal},
		{provider.GCS, `{"gcs_access_key_id":"a","gcs_secret_access_key":"b"}`, false, provider.AuthGCSHMAC},
		{provider.GCS, `{"gcs_service_account_json":"{}","auth_method":"service_account"}`, false, provider.AuthGCSServiceAccount},
		// --auth-method on the command line wins.
		{provider.AWS, `{"aws_access_key_id":"a","aws_secret_access_key":"b"}`, true, provider.AuthAzureSAS},
	} {
		t.Setenv(authEnv+secretenv.FileSuffix, secretFile(t, tc.set))
		cfg := config.DefaultConfig()
		cfg.Provider = tc.prov
		if err := contractCredentials(cfg, tc.given, false); err != nil {
			t.Fatal(err)
		}
		if cfg.AuthMethod != tc.want {
			t.Errorf("%s %s: auth %q, want %q", tc.prov, tc.set, cfg.AuthMethod, tc.want)
		}
	}
}
