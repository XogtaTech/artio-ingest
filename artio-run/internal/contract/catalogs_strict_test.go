package contract

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// docs/config-keys.json is the schema artio-etl and artio-ingest-api read
// the same file against; the code's lists must be that file's.
func TestCatalogKeysMatchDocs(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("..", "..", "..", "docs", "config-keys.json"))
	if err != nil {
		t.Fatal(err)
	}
	var d struct {
		Catalogs struct {
			EntryKeys         []string            `json:"entry_keys"`
			Access            []string            `json:"access"`
			Egress            []string            `json:"egress"`
			CheckedProperties map[string][]string `json:"checked_properties"`
		} `json:"catalogs"`
	}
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
	same("entry keys", catalogEntryKeys, d.Catalogs.EntryKeys)
	same("access", []string{"read", "readwrite"}, d.Catalogs.Access)
	same("egress", []string{string(EgressProtected), string(EgressPermitted)}, d.Catalogs.Egress)
	if len(d.Catalogs.CheckedProperties) != 1 {
		t.Errorf("checked properties: docs list %v, code checks only %s", d.Catalogs.CheckedProperties, RestTLSSkipVerify)
	}
	same(RestTLSSkipVerify, []string{"true", "false"}, d.Catalogs.CheckedProperties[RestTLSSkipVerify])
}

func lake(extra map[string]any) map[string]any {
	e := map[string]any{
		"kind": "rest", "warehouse": "s3://warehouse/", "access": "readwrite",
		"properties": map[string]string{"uri": "https://catalog.internal:8181"},
	}
	for k, v := range extra {
		e[k] = v
	}
	return map[string]any{"bank-lake": e}
}

func TestTheCatalogsFileIsStrict(t *testing.T) {
	for name, tc := range map[string]struct {
		extra   map[string]any
		refused string
	}{
		"accepted":                 {map[string]any{"egress": "permitted", "landing": "s3://warehouse/landed", "also": []string{}}, ""},
		"mistyped egress":          {map[string]any{"egres": "permitted"}, `catalogs entry "bank-lake": unknown key "egres"`},
		"mistyped propertiesRef":   {map[string]any{"propertiesref": map[string]string{"credential": "env:X"}}, `unknown key "propertiesref"`},
		"unknown egress value":     {map[string]any{"egress": "open"}, `egress "open" (protected|permitted)`},
		"unknown access value":     {map[string]any{"access": "write"}, `access "write" (read|readwrite)`},
		"skip-verify true":         {map[string]any{"properties": map[string]string{"uri": "https://c:8181", "rest.tls.skip-verify": "TRUE"}}, ""},
		"skip-verify false":        {map[string]any{"properties": map[string]string{"uri": "https://c:8181", "rest.tls.skip-verify": "false"}}, ""},
		"skip-verify malformed":    {map[string]any{"properties": map[string]string{"uri": "https://c:8181", "rest.tls.skip-verify": "yes"}}, `rest.tls.skip-verify is "yes"; it is true or false`},
		"skip-verify by reference": {map[string]any{"propertiesRef": map[string]string{"rest.tls.skip-verify": "env:SKIP"}}, "is a setting, not a secret"},
		"wrong type":               {map[string]any{"also": "bank-lake-dr"}, `catalogs entry "bank-lake"`},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := loadNamed(t, "", lake(tc.extra))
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

func TestAnUnverifiedCatalogIsHonouredAndSaid(t *testing.T) {
	cats := lake(map[string]any{
		"properties": map[string]string{"uri": "https://c:8181", "rest.tls.skip-verify": "true"},
		"also":       []string{"dr-lake"},
	})
	cats["dr-lake"] = map[string]any{
		"kind": "rest", "warehouse": "s3://dr/", "access": "readwrite",
		"properties": map[string]string{"uri": "https://dr:8181", "rest.tls.skip-verify": "True"},
	}
	c, err := loadNamed(t, "", cats)
	if err != nil {
		t.Fatal(err)
	}
	got := c.UnverifiedCatalogs()
	if len(got) != 2 || got[0].Catalog != "bank-lake" || got[1].Catalog != "dr-lake" || got[0].Verify {
		t.Fatalf("UnverifiedCatalogs = %+v", got)
	}
	if w := got[1].Warning(); !strings.Contains(w, `catalog "dr-lake"`) || !strings.Contains(w, "rest.tls.skip-verify=True") {
		t.Fatalf("warning = %q", w)
	}
	// The loader still gets the setting: the catalog is the customer's.
	props, err := CatalogProps(t.Context(), c.Destination.Catalog)
	if err != nil || !strings.Contains(props, `"rest.tls.skip-verify":"true"`) {
		t.Fatalf("props = %s, %v", props, err)
	}

	verified, err := loadNamed(t, "", lake(nil))
	if err != nil {
		t.Fatal(err)
	}
	if got := verified.UnverifiedCatalogs(); len(got) != 0 {
		t.Fatalf("a verified catalog listed: %+v", got)
	}
}
