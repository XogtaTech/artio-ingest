package reverse

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// docKeys is docs/config-keys.json, the schema artio-etl reads the same
// file against.
type docKeys struct {
	Connections struct {
		FileKeys         []string            `json:"file_keys"`
		EntryKeys        []string            `json:"entry_keys"`
		Egress           []string            `json:"egress"`
		DriverProperties map[string][]string `json:"driver_properties"`
	} `json:"connections"`
}

func TestConnectionKeysMatchDocs(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "config-keys.json"))
	if err != nil {
		t.Fatal(err)
	}
	var d docKeys
	if err := json.Unmarshal(b, &d); err != nil {
		t.Fatal(err)
	}
	same := func(what string, got, want []string) {
		t.Helper()
		g, w := slices.Sorted(slices.Values(got)), slices.Sorted(slices.Values(want))
		if !slices.Equal(g, w) {
			t.Errorf("%s: code has %v, docs/config-keys.json has %v", what, g, w)
		}
	}
	same("file keys", connectionFileKeys, d.Connections.FileKeys)
	same("entry keys", connectionEntryKeys, d.Connections.EntryKeys)
	same("egress", []string{"protected", "permitted"}, d.Connections.Egress)
	if len(driverProperties) != len(d.Connections.DriverProperties) {
		t.Errorf("drivers: code has %d, docs %d", len(driverProperties), len(d.Connections.DriverProperties))
	}
	for drv, want := range d.Connections.DriverProperties {
		same("driver "+drv, driverProperties[drv], want)
	}
}

func TestConnectionsFileIsStrict(t *testing.T) {
	for name, tc := range map[string]struct {
		body    string
		refused string // fragment; "" for accepted
	}{
		"accepted": {`{"connections":{"settlement":{"driver":"kafka","egress":"permitted",
			"properties":{"brokers":"k:9093","tls":"true","sasl_mechanism":"SCRAM-SHA-512","username":"u"},
			"propertiesRef":{"password":"env:PW"}}}}`, ""},
		"database properties pass through": {`{"connections":{"pg":{"url":"postgres://h/db","properties":{"sslmode":"verify-full","anything":"x"}}}}`, ""},
		"jdbc driver class passes through": {`{"connections":{"ora":{"driver":"oracle.jdbc.OracleDriver","url":"oracle://h/s","properties":{"oracle.net.ssl_server_dn_match":"true"}}}}`, ""},
		"mistyped egress key":              {`{"connections":{"settlement":{"driver":"file","basePath":"/x","egres":"permitted"}}}`, `connections entry "settlement": unknown key "egres"`},
		"mistyped tls property":            {`{"connections":{"settlement":{"driver":"kafka","properties":{"brokers":"k:9093","tsl":"true"}}}}`, `a kafka connection has no property "tsl" in properties`},
		"mistyped tls in propertiesRef":    {`{"connections":{"settlement":{"driver":"kafka","properties":{"brokers":"k:9093"},"propertiesRef":{"tls_cert":"file:/ca"}}}}`, `no property "tls_cert" in propertiesRef`},
		"driver matched in any case":       {`{"connections":{"settlement":{"driver":" Kafka ","properties":{"tsl":"true"}}}}`, `no property "tsl"`},
		"sftp unknown property":            {`{"connections":{"drop":{"driver":"sftp","url":"sftp://h","properties":{"knownhosts":"x"}}}}`, `a sftp connection has no property "knownhosts"`},
		"file unknown property":            {`{"connections":{"out":{"driver":"file","basePath":"/x","properties":{"mode":"0640"}}}}`, `no property "mode"`},
		"unknown egress value":             {`{"connections":{"settlement":{"driver":"file","basePath":"/x","egress":"allowed"}}}`, `egress "allowed" (protected|permitted)`},
		"unknown top-level key":            {`{"connections":{},"connection":{}}`, `the file: unknown key "connection"`},
		"no connections object":            {`{}`, `no "connections" object`},
		"entry not an object":              {`{"connections":{"x":"postgres://h"}}`, `connections entry "x" is not an object`},
		"wrong type":                       {`{"connections":{"x":{"properties":{"port":5432}}}}`, `connections entry "x"`},
		"not an object":                    {`[]`, "cannot unmarshal"},
	} {
		t.Run(name, func(t *testing.T) {
			p := write(t, t.TempDir(), "conns.json", tc.body)
			_, err := LoadConnections(p)
			switch {
			case tc.refused == "" && err != nil:
				t.Fatalf("refused: %v", err)
			case tc.refused != "" && err == nil:
				t.Fatalf("accepted; want a refusal naming %q", tc.refused)
			case tc.refused != "" && !strings.Contains(err.Error(), tc.refused):
				t.Fatalf("err = %v; want %q", err, tc.refused)
			}
		})
	}
}
