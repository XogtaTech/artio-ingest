package pipeline

import (
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// ARTIO_S3_PROPS carries the store's credentials, so it comes from
// ARTIO_S3_PROPS_FILE by default and from the variable only when opted in.
func TestS3PropsComeFromAFile(t *testing.T) {
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(secretenv.RequireFilesVar, "")
	props := "s3.endpoint=http://127.0.0.1:9000,s3.region=us-east-1,s3.access-key-id=a,s3.secret-access-key=b"
	u, _ := url.Parse("s3://mirror/prefix")

	t.Setenv("ARTIO_S3_PROPS", props)
	if _, err := bucketURLFor(u); !errors.Is(err, secretenv.ErrEnvRefused) ||
		!strings.Contains(err.Error(), "ARTIO_S3_PROPS_FILE") {
		t.Fatalf("default: err = %v, want a refusal naming ARTIO_S3_PROPS_FILE", err)
	}

	t.Setenv(secretenv.AllowEnvVar, "1")
	if got, err := bucketURLFor(u); err != nil || !strings.Contains(got, "127.0.0.1") {
		t.Fatalf("opted in: %q, %v", got, err)
	}

	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv("ARTIO_S3_PROPS", "")
	p := filepath.Join(t.TempDir(), "props")
	if err := os.WriteFile(p, []byte(props+"\n"), 0o400); err != nil {
		t.Fatal(err)
	}
	t.Setenv("ARTIO_S3_PROPS_FILE", p)
	if got, err := bucketURLFor(u); err != nil || !strings.Contains(got, "127.0.0.1") {
		t.Fatalf("file: %q, %v", got, err)
	}

	// Properties with no credential in them are configuration.
	t.Setenv("ARTIO_S3_PROPS_FILE", "")
	t.Setenv("ARTIO_S3_PROPS", "s3.endpoint=http://127.0.0.1:9000,s3.path-style-access=true")
	if got, err := bucketURLFor(u); err != nil || !strings.Contains(got, "127.0.0.1") {
		t.Fatalf("no credential: %q, %v", got, err)
	}
}
