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
