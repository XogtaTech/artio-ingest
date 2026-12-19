package contract

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A contract that names its catalog: nothing in it says where the lake is.
func namedDoc(destExtra string) string {
	return `
contract: 1
name: customer
source:
  kind: unload
  copybook: /tmp/cust.cpy
  data: /tmp/cust.dat
  code_page: cp037
schema:
  fields:
    - name: CUSTOMER_ID
      type: integer
      nullable: false
destination:
  format: iceberg
  catalog: bank-lake
  table: raw.customer
` + destExtra + `  load:
    mode: append
policy:
  schema_check: fingerprint
  on_drift: fail
run:
  flow: direct-ingest
`
}

// loadNamed writes the contract and a catalogs file, and loads the one
// against the other the way -catalogs-file does.
func loadNamed(t *testing.T, destExtra string, catalogs map[string]any) (*Contract, error) {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "contract.yaml")
	if err := os.WriteFile(path, []byte(namedDoc(destExtra)), 0o600); err != nil {
		t.Fatal(err)
	}
	if catalogs != nil {
		b, _ := json.Marshal(catalogs)
		cf := filepath.Join(dir, "catalogs.json")
		if err := os.WriteFile(cf, b, 0o600); err != nil {
			t.Fatal(err)
		}
		SetCatalogsFile(cf)
	} else {
		SetCatalogsFile("")
		t.Setenv(CatalogsFileEnv, "")
	}
	t.Cleanup(func() { SetCatalogsFile("") })
	return Load(path)
}

var localLake = map[string]any{
	"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "s3://warehouse/", "access": "readwrite",
		"properties": map[string]string{"uri": "http://localhost:8182", "s3.endpoint": "http://localhost:9000"},
	},
}

func TestANamedCatalogIsTheEnvironmentsLake(t *testing.T) {
	c, err := loadNamed(t, "", localLake)
	if err != nil {
		t.Fatal(err)
	}
	d := c.Destination
	if d.Catalog.Provider != "rest" || d.Catalog.URI != "http://localhost:8182" {
		t.Fatalf("catalog resolved as %+v", d.Catalog)
	}
	if d.LandedPrefix != "s3://warehouse/landed/customer" {
		t.Fatalf("landed prefix %q: the warehouse's landed/, one directory per table", d.LandedPrefix)
	}
	if len(d.Mirrors) != 0 || len(d.CatalogsAlso) != 0 {
		t.Fatalf("one lake, yet mirrors %v and catalogs %+v", d.Mirrors, d.CatalogsAlso)
	}
	props, err := CatalogProps(context.Background(), d.Catalog)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := json.Unmarshal([]byte(props), &got); err != nil {
		t.Fatalf("properties are not the JSON the loader reads: %q", props)
	}
	if got["s3.endpoint"] != "http://localhost:9000" || got["warehouse"] != "s3://warehouse/" || got["uri"] != "" {
		t.Fatalf("properties %v: storage settings and the warehouse, the endpoint travels on its own", got)
	}
}

// A kerberised CDP lake: the client configuration directory and the keytab
// login reach artio-load as the catalogs file has them, the keytab's path a
// path and not a secret.
func TestAKerberisedHiveCatalogsPropertiesReachTheLoader(t *testing.T) {
	cdp := map[string]any{
		"bank-lake": map[string]any{
			"kind": "hive", "warehouse": "hdfs://nameservice1/warehouse", "access": "readwrite", "landing": "hdfs://nameservice1/warehouse/landed",
			"properties": map[string]string{
				"uri":                "thrift://hms1.example.com:9083,thrift://hms2.example.com:9083",
				"hadoop.conf-dir":    "/etc/hive/conf",
				"kerberos.principal": "artio@EXAMPLE.COM",
				"kerberos.keytab":    "/etc/security/keytabs/artio.keytab",
				"kerberos.krb5-conf": "/etc/krb5.conf",
			},
		},
	}
	c, err := loadNamed(t, "", cdp)
	if err != nil {
		t.Fatal(err)
	}
	if c.Destination.Catalog.Provider != "hive" || !strings.HasPrefix(c.Destination.Catalog.URI, "thrift://hms1") {
		t.Fatalf("catalog resolved as %+v", c.Destination.Catalog)
	}
	props, err := CatalogProps(context.Background(), c.Destination.Catalog)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	if err := json.Unmarshal([]byte(props), &got); err != nil {
		t.Fatal(err)
	}
	for k, want := range map[string]string{
		"hadoop.conf-dir": "/etc/hive/conf", "kerberos.principal": "artio@EXAMPLE.COM",
		"kerberos.keytab": "/etc/security/keytabs/artio.keytab", "kerberos.krb5-conf": "/etc/krb5.conf",
		"warehouse": "hdfs://nameservice1/warehouse",
	} {
		if got[k] != want {
			t.Errorf("%s = %q, want %q", k, got[k], want)
		}
	}
}

// The same contract in another environment: three lakes, one load.
func TestTheSameContractLandsInEveryLakeTheEnvironmentNames(t *testing.T) {
	t.Setenv("TEST_UNITY_CREDENTIAL", "id:secret,with,commas")
	cats := map[string]any{
		"bank-lake": map[string]any{
			"kind": "glue", "warehouse": "s3://bank-aws/",
			"properties": map[string]string{"glue.region": "us-east-1"},
			"also":       []string{"bank-lake-gcp", "bank-lake-azure"},
		},
		"bank-lake-gcp": map[string]any{
			"kind": "biglake", "warehouse": "bl://projects/p/catalogs/c", "landing": "gs://bank-gcp/landed",
		},
		"bank-lake-azure": map[string]any{
			"kind": "unity", "warehouse": "bank_dbx", "landing": "@table",
			"properties":    map[string]string{"uri": "https://adb.example/api/2.1/unity-catalog/iceberg-rest"},
			"propertiesRef": map[string]string{"credential": "env:TEST_UNITY_CREDENTIAL"},
		},
	}
	c, err := loadNamed(t, "", cats)
	if err != nil {
		t.Fatal(err)
	}
	d := c.Destination
	if d.Catalog.Provider != "glue" || d.Catalog.URI != "glue://us-east-1" || d.LandedPrefix != "s3://bank-aws/landed/customer" {
		t.Fatalf("primary %+v landing %q", d.Catalog, d.LandedPrefix)
	}
	if len(d.Mirrors) != 1 || d.Mirrors[0] != "gs://bank-gcp/landed/customer" {
		t.Fatalf("mirrors %v: BigLake's landing gets a copy, Unity's table decides its own", d.Mirrors)
	}
	if len(d.CatalogsAlso) != 2 {
		t.Fatalf("further catalogs %+v", d.CatalogsAlso)
	}
	gcp, azure := d.CatalogsAlso[0], d.CatalogsAlso[1]
	if gcp.Name != "bank-lake-gcp" || gcp.Catalog.Provider != "biglake" || gcp.Mirror != "gs://bank-gcp/landed/customer" ||
		!strings.HasPrefix(gcp.Catalog.URI, "https://biglake.googleapis.com/") {
		t.Fatalf("gcp %+v", gcp)
	}
	if azure.Name != "bank-lake-azure" || azure.Catalog.Provider != "unity" || azure.Mirror != TablePrefix {
		t.Fatalf("azure %+v", azure)
	}
	props, err := CatalogProps(context.Background(), azure.Catalog)
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]string
	_ = json.Unmarshal([]byte(props), &got)
	if got["credential"] != "id:secret,with,commas" || got["warehouse"] != "bank_dbx" {
		t.Fatalf("unity properties %v: the reference resolved, and whole", got)
	}
}

func TestANamedCatalogIsRefusedWhenItCannotBeFound(t *testing.T) {
	for _, tc := range []struct {
		name     string
		extra    string
		catalogs map[string]any
		want     string
	}{
		{"no catalogs file", "", nil, "give the catalogs file"},
		{"not in the file", "", map[string]any{"other": map[string]any{"kind": "rest", "properties": map[string]string{"uri": "x"}}},
			`"bank-lake" is not in`},
		{"the contract also says where it is", "  landed_prefix: s3://landing/customer\n", localLake, "remove landed_prefix"},
		{"no endpoint", "", map[string]any{"bank-lake": map[string]any{"kind": "rest", "warehouse": "s3://w/"}}, "needs properties.uri"},
		{"nowhere to land", "", map[string]any{"bank-lake": map[string]any{"kind": "unity", "warehouse": "dbx",
			"properties": map[string]string{"uri": "https://u"}}}, "needs landing"},
		{"a glue region by reference", "", map[string]any{"bank-lake": map[string]any{"kind": "glue", "warehouse": "s3://w/",
			"propertiesRef": map[string]string{"glue.region": "env:REGION"}}}, "glue.region is a property"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := loadNamed(t, tc.extra, tc.catalogs)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, err)
			}
		})
	}
}

// A value in a catalogs file posing as a reference is refused the way one in
// a contract's props_ref is.
func TestANamedCatalogsReferencesAreCheckedAsReferences(t *testing.T) {
	cats := map[string]any{"bank-lake": map[string]any{
		"kind": "rest", "warehouse": "s3://w/", "properties": map[string]string{"uri": "http://c"},
		"propertiesRef": map[string]string{"s3.secret-access-key": "plaintext-secret"},
	}}
	if _, err := loadNamed(t, "", cats); err == nil || !strings.Contains(err.Error(), "credential reference") {
		t.Fatalf("a value as a reference accepted: %v", err)
	}
}

// The inline form is unchanged, and an inline catalog's properties still come
// from its props_ref.
func TestAnInlineCatalogLoadsAsBefore(t *testing.T) {
	SetCatalogsFile("")
	c, err := loadMirrorDoc(t, "")
	if err != nil {
		t.Fatal(err)
	}
	if c.Destination.Catalog.Name != "" || c.Destination.Catalog.URI != "https://catalog.example" ||
		c.Destination.LandedPrefix != "s3://landing/customer" {
		t.Fatalf("inline catalog %+v landing %q", c.Destination.Catalog, c.Destination.LandedPrefix)
	}
	t.Setenv("TEST_CATALOG_PROPS", "warehouse=w")
	props, err := CatalogProps(context.Background(), Catalog{PropsRef: "env:TEST_CATALOG_PROPS"})
	if err != nil || props != "warehouse=w" {
		t.Fatalf("props_ref resolved as %q, %v", props, err)
	}
}
