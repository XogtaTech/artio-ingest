package contract

import (
	"strings"
	"testing"
)

func hanaContract() *Contract {
	c := patientContract()
	c.Source = Source{Kind: "hana", DSNRef: "env:HANA_PASSWORD", Table: "EMR.PATIENT",
		Options: map[string]string{"host": "hana:39041", "user": "ARTIO"}}
	return c
}

func TestAConnectorKindValidates(t *testing.T) {
	if err := hanaContract().Validate(); err != nil {
		t.Fatalf("a hana contract: %v", err)
	}
	if !IsConnector("hana") || IsConnector("sql") || IsConnector("Hana") || IsConnector("") {
		t.Fatal("IsConnector misjudges a kind")
	}
}

func TestAConnectorIsRefusedWhatItCannotDo(t *testing.T) {
	for name, tc := range map[string]struct {
		edit func(*Contract)
		want string
	}{
		"table and query":   {func(c *Contract) { c.Source.Query = "SELECT 1" }, "exactly one of table or query"},
		"neither":           {func(c *Contract) { c.Source.Table = "" }, "exactly one of table or query"},
		"a watermark":       {func(c *Contract) { c.Extract.WatermarkColumn = "UPDATED_TS" }, "reads its table or query whole"},
		"parallel":          {func(c *Contract) { c.Extract.Parallel, c.Extract.PartitionColumn = 4, "PATIENT_ID" }, "one source, in order"},
		"an engine":         {func(c *Contract) { c.Source.Engine = "postgres" }, "is for kind sql"},
		"a password option": {func(c *Contract) { c.Source.Options["password"] = "x" }, "belongs in dsn_ref"},
		"a value as ref":    {func(c *Contract) { c.Source.DSNRef = "hunter2" }, "credential reference"},
		"an uppercase kind": {func(c *Contract) { c.Source.Kind = "HANA" }, "invalid"},
	} {
		c := hanaContract()
		tc.edit(c)
		err := c.Validate()
		if err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v (want %q)", name, err, tc.want)
		}
	}
}

func TestOptionsAreOnlyForConnectors(t *testing.T) {
	c := patientContract()
	c.Source.Options = map[string]string{"host": "x"}
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "source.options is for a connector") {
		t.Fatalf("options on a sql source: %v", err)
	}
}

// Connector contract v2 (experimental) is a connector source's choice, and
// the one that lets it keep a watermark; it changes nothing else a connector
// is refused.
func TestConnectorContractV2(t *testing.T) {
	c := hanaContract()
	c.Source.Contract = "v2"
	c.Extract.WatermarkColumn = c.Schema.Fields[0].Name
	if err := c.Validate(); err != nil {
		t.Fatalf("a v2 connector source with a watermark: %v", err)
	}
	for name, tc := range map[string]struct {
		edit func(*Contract)
		want string
	}{
		"an unknown version": {func(c *Contract) { c.Source.Contract = "v3" }, "source.contract \"v3\" invalid"},
		"parallel under v2": {func(c *Contract) {
			c.Source.Contract, c.Extract.Parallel, c.Extract.PartitionColumn = "v2", 4, c.Schema.Fields[0].Name
		}, "one source, in order"},
		"a watermark under v1": {func(c *Contract) {
			c.Source.Contract, c.Extract.WatermarkColumn = "v1", c.Schema.Fields[0].Name
		}, "set source.contract: v2"},
	} {
		c := hanaContract()
		tc.edit(c)
		if err := c.Validate(); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v (want %q)", name, err, tc.want)
		}
	}
	c = patientContract()
	c.Source.Contract = "v2"
	if err := c.Validate(); err == nil || !strings.Contains(err.Error(), "source.contract is for a connector") {
		t.Fatalf("contract on a sql source: %v", err)
	}
}
