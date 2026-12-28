package main

import "testing"

// A GCP service-account key is a JSON document full of commas. Split on those,
// every fragment still looks like something, so the damage is silent: the
// catalog simply reports a credential it cannot use.
func TestParsePropsKeepsJSONCredentialsIntact(t *testing.T) {
	raw := `{"gcs.jsonkey":"{\"type\":\"service_account\",\"project_id\":\"p\",\"private_key\":\"-----BEGIN PRIVATE KEY-----\\nabc,def\\n-----END PRIVATE KEY-----\"}","gcs.credtype":"serviceaccountkey"}`
	got := parseProps(raw)

	if len(got) != 2 {
		t.Fatalf("want 2 properties, got %d: %v", len(got), got)
	}
	key := got["gcs.jsonkey"]
	if key == "" {
		t.Fatal("gcs.jsonkey missing")
	}
	for _, want := range []string{`"type":"service_account"`, `abc,def`, `END PRIVATE KEY`} {
		if !contains(key, want) {
			t.Errorf("credential lost %q:\n%s", want, key)
		}
	}
	if got["gcs.credtype"] != "serviceaccountkey" {
		t.Errorf("gcs.credtype = %q", got["gcs.credtype"])
	}
}

// The comma form is what almost every property is written as, and it has to
// keep working.
func TestParsePropsCommaForm(t *testing.T) {
	got := parseProps("s3.endpoint=http://localhost:9000, s3.path-style-access=true")
	if got["s3.endpoint"] != "http://localhost:9000" {
		t.Errorf("s3.endpoint = %q", got["s3.endpoint"])
	}
	if got["s3.path-style-access"] != "true" {
		t.Errorf("s3.path-style-access = %q", got["s3.path-style-access"])
	}
}

func TestParsePropsEmpty(t *testing.T) {
	if got := parseProps("   "); len(got) != 0 {
		t.Errorf("want empty, got %v", got)
	}
}

// joinPrefix is the fix for a key that swallowed its own configuration. The
// query string carries the endpoint, region and addressing style, so it has to
// stay a query string rather than becoming part of the object name.
func TestJoinPrefixKeepsQueryOutOfTheKey(t *testing.T) {
	for _, tc := range []struct {
		name, prefix, file, want string
	}{
		{
			"object store with configuration",
			"s3://warehouse/landed/cust?endpoint=http://localhost:9000&region=us-east-1",
			"part-00001.parquet",
			"s3://warehouse/landed/cust/part-00001.parquet?endpoint=http://localhost:9000&region=us-east-1",
		},
		{
			"object store without configuration",
			"s3://warehouse/landed",
			"part.parquet",
			"s3://warehouse/landed/part.parquet",
		},
		{
			"trailing slash",
			"s3://warehouse/landed/",
			"part.parquet",
			"s3://warehouse/landed/part.parquet",
		},
		{
			"azure",
			"abfss://container@account.dfs.core.windows.net/landed",
			"part.parquet",
			"abfss://container@account.dfs.core.windows.net/landed/part.parquet",
		},
		{"a blank stays one", "s3://lake/raw data/cust?region=eu", "part.parquet", "s3://lake/raw data/cust/part.parquet?region=eu"},
		{"local path", "/var/landed", "part.parquet", "/var/landed/part.parquet"},
		{"a local path with a question mark", "/var/landed?", "part.parquet", "/var/landed?/part.parquet"},
		{"file url", "file:///var/landed", "part.parquet", "file:///var/landed/part.parquet"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := joinPrefix(tc.prefix, tc.file); got != tc.want {
				t.Errorf("joinPrefix(%q, %q)\n got %q\nwant %q",
					tc.prefix, tc.file, got, tc.want)
			}
		})
	}
}

// The table's FileIO takes a query for a part of the name: a file was pushed to
// one name, and the table was given another, so nothing was ever committed.
func TestATableNamesAFileWithoutItsStoresSettings(t *testing.T) {
	for prefix, want := range map[string]string{
		"s3://lake/landed/?endpoint=https://s3.example:9000&region=eu": "s3://lake/landed",
		"s3://lake/raw data": "s3://lake/raw data",
		"/var/landed?":       "/var/landed?",
		"file:///var/a?b/":   "file:///var/a?b",
	} {
		if got := storedPrefix(prefix); got != want {
			t.Errorf("%s: %s, want %s", prefix, got, want)
		}
	}
}

func contains(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}
