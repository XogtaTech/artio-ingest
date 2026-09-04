package contract

import (
	"strings"
	"testing"
)

// A further catalog is told about the copy a mirror holds, and only that.

func TestACatalogAlsoParsesAndDefaultsItsProvider(t *testing.T) {
	c, err := loadMirrorDoc(t, `
  mirrors:
    - gs://landing-gcp/customer
  catalogs_also:
    - name: gcp
      catalog:
        uri: https://biglake.example/iceberg
      mirror: gs://landing-gcp/customer
`)
	if err != nil {
		t.Fatal(err)
	}
	if len(c.Destination.CatalogsAlso) != 1 {
		t.Fatalf("catalogs_also: %+v", c.Destination.CatalogsAlso)
	}
	a := c.Destination.CatalogsAlso[0]
	if a.Name != "gcp" || a.Catalog.Provider != "rest" || a.Catalog.Type != "rest" || a.Mirror != "gs://landing-gcp/customer" {
		t.Fatalf("parsed: %+v", a)
	}
}

func TestACatalogAlsoMustReadAMirrorThatIsWritten(t *testing.T) {
	_, err := loadMirrorDoc(t, `
  mirrors:
    - gs://landing-gcp/customer
  catalogs_also:
    - name: azure
      catalog:
        provider: polaris
        uri: https://polaris.example/api/catalog
      mirror: abfss://landing@acct.dfs.core.windows.net/customer
`)
	if err == nil || !strings.Contains(err.Error(), "not one of") {
		t.Fatalf("a catalog over an unwritten mirror accepted: %v", err)
	}
}

func TestACatalogAlsoNeedsANameAnEndpointAndAMirror(t *testing.T) {
	for _, tc := range []struct{ doc, want string }{
		{`
  mirrors: [gs://landing-gcp/customer]
  catalogs_also:
    - catalog: {uri: https://x}
      mirror: gs://landing-gcp/customer
`, "no name"},
		{`
  mirrors: [gs://landing-gcp/customer]
  catalogs_also:
    - name: gcp
      catalog: {provider: rest}
      mirror: gs://landing-gcp/customer
`, "needs catalog.uri"},
		{`
  mirrors: [gs://landing-gcp/customer]
  catalogs_also:
    - name: gcp
      catalog: {uri: https://x}
`, "needs mirror"},
		{`
  mirrors: [gs://landing-gcp/customer, s3://b/customer]
  catalogs_also:
    - name: gcp
      catalog: {uri: https://x}
      mirror: gs://landing-gcp/customer
    - name: gcp
      catalog: {uri: https://y}
      mirror: s3://b/customer
`, "named twice"},
	} {
		_, err := loadMirrorDoc(t, tc.doc)
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Fatalf("want %q, got %v", tc.want, err)
		}
	}
}
