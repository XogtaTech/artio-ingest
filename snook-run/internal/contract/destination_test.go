package contract

import (
	"strings"
	"testing"
)

// Authoring is the last place a person is looking at the contract. A
// destination that is merely non-empty passes review, gets committed, and then
// fails on the first catalog call — so these check shape, not presence.

func destContract(table, uri, provider string) *Contract {
	c := patientContract()
	c.Destination.Table = table
	c.Destination.Catalog.URI = uri
	c.Destination.Catalog.Provider = provider
	c.Destination.Catalog.Type = provider
	return c
}

func TestTableNeedsANamespace(t *testing.T) {
	// Caught by authoring a pipeline through the UI: the contract validated
	// clean with the contract's own name as the table, because nothing had
	// filled the field and nothing checked it.
	err := destContract("uitest-csv", "https://cat", "rest").Validate()
	if err == nil {
		t.Fatal("a table with no namespace was accepted")
	}
	if !strings.Contains(err.Error(), "namespace") {
		t.Errorf("error does not say what is wrong: %v", err)
	}
}

func TestNamespacedTableAccepted(t *testing.T) {
	if err := destContract("raw.customers", "https://cat", "rest").Validate(); err != nil {
		t.Fatalf("raw.customers rejected: %v", err)
	}
}

func TestEmptyHalvesOfATableNameRefused(t *testing.T) {
	for _, table := range []string{".customers", "raw.", "."} {
		if err := destContract(table, "https://cat", "rest").Validate(); err == nil {
			t.Errorf("table %q was accepted", table)
		}
	}
}

func TestRestCatalogURIMustBeAURL(t *testing.T) {
	// The same run produced uri: raw.uitest_csv — a table name in the catalog
	// field. Every REST call would have been built onto it.
	err := destContract("raw.customers", "raw.uitest_csv", "rest").Validate()
	if err == nil {
		t.Fatal("a bare name was accepted as a REST catalog URI")
	}
	if !strings.Contains(err.Error(), "URL") {
		t.Errorf("error does not say what is wrong: %v", err)
	}
}

func TestNonHTTPCatalogsKeepTheirOwnAddressing(t *testing.T) {
	// Glue takes a region, hive a metastore address. Requiring a URL of those
	// would reject contracts that are correct.
	for _, provider := range []string{"glue", "hive", "sql"} {
		c := destContract("raw.customers", "us-east-1", provider)
		if err := c.Validate(); err != nil {
			t.Errorf("%s catalog rejected for a non-URL address: %v", provider, err)
		}
	}
}

func TestTheScaleMatrixContractsStillValidate(t *testing.T) {
	// Everything the 234-pipeline run produced used namespace.table against a
	// real REST endpoint. If this tightening broke those, it is too tight.
	for _, table := range []string{"emr.csv_patient", "raw.customers_avro", "emr.pg_patient"} {
		if err := destContract(table, "http://localhost:8181", "rest").Validate(); err != nil {
			t.Errorf("%s rejected: %v", table, err)
		}
	}
}

// Unity names things in three parts and its column tags in four. A two-part
// table leaves the catalog to be guessed, and the guess would tag a column in
// whichever catalog happens to have that schema and table — so a mask bound to
// the tag protects the wrong data while appearing to work. snook-load refuses
// to guess, but only once the rows have already landed.

func TestAUnityDestinationNeedsAThreePartTable(t *testing.T) {
	err := destContract("raw.customers", "https://w.cloud.databricks.com", "unity").Validate()
	if err == nil {
		t.Fatal("a two-part table was accepted for a unity catalog")
	}
	if !strings.Contains(err.Error(), "three parts") ||
		!strings.Contains(err.Error(), "catalog.schema.table") {
		t.Errorf("error does not say what is wrong: %v", err)
	}
}

func TestAThreePartTableSatisfiesUnity(t *testing.T) {
	c := destContract("main.raw.customers", "https://w.cloud.databricks.com", "unity")
	if err := c.Validate(); err != nil {
		t.Fatalf("main.raw.customers rejected for unity: %v", err)
	}
}

func TestEmptyPartsOfAUnityTableAreRefused(t *testing.T) {
	for _, table := range []string{"main..customers", ".raw.customers", "main.raw.", "main.raw.customers.card"} {
		if err := destContract(table, "https://w.cloud.databricks.com", "unity").Validate(); err == nil {
			t.Errorf("unity table %q was accepted", table)
		}
	}
}

func TestOtherCatalogsStillTakeTwoParts(t *testing.T) {
	// The three-part rule is Unity's, not everyone's: a REST or Glue
	// destination naming namespace.table is correct and must stay so.
	for _, provider := range []string{"rest", "polaris", "glue", "hive", "sql"} {
		if err := destContract("raw.customers", "https://cat", provider).Validate(); err != nil {
			t.Errorf("%s rejected a two-part table: %v", provider, err)
		}
	}
}

func TestAUnityCatalogAlsoAlsoNeedsAThreePartTable(t *testing.T) {
	// The further catalog publishes the same classification against the same
	// destination.table, so it needs the name Unity can address just as much
	// as a primary destination does.
	c := destContract("raw.customers", "https://cat", "rest")
	c.Destination.Mirrors = []string{"abfss://landing@acct.dfs.core.windows.net/customer"}
	c.Destination.CatalogsAlso = []AlsoCatalog{{
		Name:    "databricks",
		Catalog: Catalog{Provider: "unity", Type: "unity", URI: "https://w.cloud.databricks.com/api/2.1/unity-catalog/iceberg"},
		Mirror:  "abfss://landing@acct.dfs.core.windows.net/customer",
	}}
	err := c.Validate()
	if err == nil {
		t.Fatal("a two-part table was accepted with a unity catalogs_also entry")
	}
	if !strings.Contains(err.Error(), "three parts") {
		t.Errorf("error does not say what is wrong: %v", err)
	}

	c.Destination.Table = "main.raw.customers"
	if err := c.Validate(); err != nil {
		t.Fatalf("three-part table rejected with a unity catalogs_also entry: %v", err)
	}
}

// A Unity managed table's location is Unity's to choose, so the contract
// cannot name a prefix for it. @table is how a further catalog says so.

func TestACatalogAlsoMayDeferToItsTablesOwnLocation(t *testing.T) {
	c := destContract("main.raw.customers", "https://cat", "rest")
	c.Destination.CatalogsAlso = []AlsoCatalog{{
		Name:    "databricks",
		Catalog: Catalog{Provider: "unity", Type: "unity", URI: "https://w.cloud.databricks.com/api/2.1/unity-catalog/iceberg"},
		Mirror:  TablePrefix,
	}}
	// Deliberately no destination.mirrors: @table names no location the run
	// wrote to, so requiring one to be declared would be requiring a mirror
	// nobody writes.
	if err := c.Validate(); err != nil {
		t.Fatalf("@table mirror rejected: %v", err)
	}
}

func TestALiteralMirrorStillHasToBeOneThatIsWritten(t *testing.T) {
	c := destContract("main.raw.customers", "https://cat", "rest")
	c.Destination.CatalogsAlso = []AlsoCatalog{{
		Name:    "databricks",
		Catalog: Catalog{Provider: "unity", Type: "unity", URI: "https://w.cloud.databricks.com/api/2.1/unity-catalog/iceberg"},
		Mirror:  "abfss://landing@acct.dfs.core.windows.net/customer",
	}}
	err := c.Validate()
	if err == nil {
		t.Fatal("a catalog over an unwritten mirror was accepted")
	}
	if !strings.Contains(err.Error(), "not one of") {
		t.Errorf("error does not say what is wrong: %v", err)
	}
}
