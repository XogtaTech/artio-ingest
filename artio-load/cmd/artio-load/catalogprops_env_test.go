package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

func strictCatalogProps(t *testing.T) {
	t.Helper()
	// Registered first, so it runs last: after the variables below are
	// restored, the process-wide mode is read from them again.
	t.Cleanup(func() { _ = secretenv.Configure(false, false) })
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	t.Setenv(catalogPropsEnv, "")
	t.Setenv(catalogPropsEnv+secretenv.FileSuffix, "")
	if err := secretenv.Configure(false, false); err != nil {
		t.Fatal(err)
	}
}

// Catalog properties that carry a credential are a secret, and a plain
// PUSHPARQ_CATALOG_PROPS holding one is refused unless the operator opted in.
// Properties with none are configuration and are read as they are.
func TestCatalogPropsWithACredentialAreASecret(t *testing.T) {
	strictCatalogProps(t)

	for _, props := range []string{
		"s3.endpoint=http://minio:9000,s3.secret-access-key=hunter2",
		`{"gcs.private-key":"hunter2","warehouse":"gs://b"}`,
	} {
		t.Setenv(catalogPropsEnv, props)
		_, err := catalogPropsFromEnv()
		if !errors.Is(err, secretenv.ErrEnvRefused) || !strings.Contains(err.Error(), "PUSHPARQ_CATALOG_PROPS_FILE") {
			t.Fatalf("%q: err = %v, want a refusal naming PUSHPARQ_CATALOG_PROPS_FILE", props, err)
		}
		if strings.Contains(err.Error(), "hunter2") {
			t.Fatalf("the refusal carries the value: %v", err)
		}
	}

	t.Setenv(catalogPropsEnv, "s3.endpoint=http://minio:9000,s3.path-style-access=true")
	if got, err := catalogPropsFromEnv(); err != nil || got != "s3.endpoint=http://minio:9000,s3.path-style-access=true" {
		t.Fatalf("credential-free props: %q, %v", got, err)
	}

	// From the file, with or without a credential.
	t.Setenv(catalogPropsEnv, "")
	p := filepath.Join(t.TempDir(), "props")
	if err := os.WriteFile(p, []byte("s3.secret-access-key=hunter2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv(catalogPropsEnv+secretenv.FileSuffix, p)
	if got, err := catalogPropsFromEnv(); err != nil || got != "s3.secret-access-key=hunter2" {
		t.Fatalf("file: %q, %v", got, err)
	}
	if runtime.GOOS != "windows" {
		if err := os.Chmod(p, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := catalogPropsFromEnv(); !errors.Is(err, secretenv.ErrPermissions) {
			t.Fatalf("a group-readable file: err = %v, want ErrPermissions", err)
		}
	}

	// Opted in, the plain variable is used, with a warning naming it.
	t.Setenv(catalogPropsEnv+secretenv.FileSuffix, "")
	t.Setenv(catalogPropsEnv, "s3.secret-access-key=hunter2")
	t.Setenv(secretenv.AllowEnvVar, "1")
	if err := secretenv.Configure(false, false); err != nil {
		t.Fatal(err)
	}
	var warn bytes.Buffer
	old := secretenv.WarnOut
	secretenv.WarnOut = &warn
	t.Cleanup(func() { secretenv.WarnOut = old })
	if got, err := catalogPropsFromEnv(); err != nil || got != "s3.secret-access-key=hunter2" {
		t.Fatalf("opted in: %q, %v", got, err)
	}
	if !strings.Contains(warn.String(), "PUSHPARQ_CATALOG_PROPS was read from the environment") ||
		strings.Contains(warn.String(), "hunter2") {
		t.Fatalf("warning: %q", warn.String())
	}
}
