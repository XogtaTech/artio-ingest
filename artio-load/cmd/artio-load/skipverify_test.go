package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
)

// rest.tls.skip-verify is the catalog owner's setting: a load honours it,
// says so, and records it; a value that is neither true nor false is
// refused before anything is opened, where the REST client would have read
// it as false and decided the certificate check by accident.
func TestCatalogSkipVerifyIsHonouredSaidAndRecorded(t *testing.T) {
	dir := t.TempDir()
	in := filepath.Join(dir, "in.json")
	if err := os.WriteFile(in, []byte(`{}`), 0o600); err != nil {
		t.Fatal(err)
	}
	flags := func(props string) *commonFlags {
		return &commonFlags{tableFormat: "iceberg", catalogURI: "https://catalog.internal:8181",
			table: "raw.t", inputManifest: in, catalogProps: props, schemaEvolution: "none",
			applySecretMode: func() error { return nil }}
	}

	for _, bad := range []string{"rest.tls.skip-verify=yes", "rest.tls.skip-verify=", `{"rest.tls.skip-verify":"1"}`} {
		if err := flags(bad).validate(); err == nil || !strings.Contains(err.Error(), "it is true or false") {
			t.Errorf("%s: err = %v; want a refusal", bad, err)
		}
		if _, err := ice.OpenCatalog(context.Background(), "rest", "https://catalog.internal:8181", parseProps(bad)); err == nil ||
			!strings.Contains(err.Error(), ice.RestTLSSkipVerify) {
			t.Errorf("%s: OpenCatalog err = %v; want a refusal before any request", bad, err)
		}
	}

	off := flags("rest.tls.skip-verify=false")
	if err := off.validate(); err != nil || off.catalogTLS != "" {
		t.Fatalf("false: err %v, catalogTLS %q", err, off.catalogTLS)
	}

	on := flags("rest.tls.skip-verify=TRUE")
	if err := on.validate(); err != nil {
		t.Fatal(err)
	}
	if on.catalogTLS != "skip-verify" {
		t.Fatalf("catalogTLS = %q", on.catalogTLS)
	}
	if got := on.props()[ice.RestTLSSkipVerify]; got != "TRUE" {
		t.Fatalf("the setting did not reach the catalog: %q", got)
	}
	im := &ingestManifest{CatalogTLS: on.catalogTLS}
	b, _ := json.Marshal(im)
	if !strings.Contains(string(b), `"catalog_tls":"skip-verify"`) {
		t.Fatalf("ingest manifest = %s", b)
	}
	b, _ = json.Marshal(&ingestManifest{})
	if strings.Contains(string(b), "catalog_tls") {
		t.Fatalf("a verified catalog recorded catalog_tls: %s", b)
	}
}
