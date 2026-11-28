package pipeline

import (
	"context"
	"net/url"
	"os"
	"strings"
	"testing"

	"gocloud.dev/blob/memblob"
)

// An ADLS location names its container in front of the account
// (container@account.dfs.core.windows.net); the driver opens the container
// as the bucket and is told the account and blob endpoint in the query.
func TestAzureURLIsTakenApart(t *testing.T) {
	for _, tc := range []struct {
		in                         string
		container, account, domain string
		host, prefix               string
	}{
		{"abfss://lake@acct.dfs.core.windows.net/landed/customer", "lake", "acct", "blob.core.windows.net", "acct.dfs.core.windows.net", "landed/customer"},
		{"wasbs://lake@acct.blob.core.windows.net/landed", "lake", "acct", "blob.core.windows.net", "acct.blob.core.windows.net", "landed"},
		{"abfss://lake@acct.dfs.core.usgovcloudapi.net/", "lake", "acct", "blob.core.usgovcloudapi.net", "acct.dfs.core.usgovcloudapi.net", ""},
		{"abfss://lake@acct/p", "lake", "acct", "", "acct", "p"},
	} {
		u, err := url.Parse(tc.in)
		if err != nil {
			t.Fatal(err)
		}
		l, err := parseAzureURL(u)
		if err != nil {
			t.Fatalf("%s: %v", tc.in, err)
		}
		got := azureLocation{container: l.container, account: l.account, domain: l.domain, host: l.host, prefix: l.prefix}
		want := azureLocation{container: tc.container, account: tc.account, domain: tc.domain, host: tc.host, prefix: tc.prefix}
		if got != want {
			t.Errorf("%s:\n got %+v\nwant %+v", tc.in, got, want)
		}
	}
}

func TestAzureURLWithoutContainerOrAccountIsRefused(t *testing.T) {
	for _, in := range []string{"abfss://acct.dfs.core.windows.net/p", "abfss://lake@/p", "wasbs://@acct.blob.core.windows.net/p"} {
		u, err := url.Parse(in)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := parseAzureURL(u); err == nil {
			t.Errorf("%s was accepted", in)
		}
	}
}

func TestAzureBucketURLNamesTheContainerAccountAndDomain(t *testing.T) {
	u, _ := url.Parse("abfss://lake@acct.dfs.core.windows.net/landed")
	got, err := azureBucketURL(u)
	if err != nil {
		t.Fatal(err)
	}
	if got != "azblob://lake?domain=blob.core.windows.net&storage_account=acct" {
		t.Fatalf("bucket URL %q", got)
	}
	// The caller's own query parameters win over the derived ones.
	u, _ = url.Parse("abfss://lake@acct.dfs.core.windows.net/landed?domain=blob.local:10000&protocol=http")
	got, err = azureBucketURL(u)
	if err != nil {
		t.Fatal(err)
	}
	if got != "azblob://lake?domain=blob.local%3A10000&protocol=http&storage_account=acct" {
		t.Fatalf("bucket URL %q", got)
	}
}

// The prefix an -out URL resolves to keeps the container: it is what the
// mirror sinks and the recorded locations are built from.
func TestSplitOutputKeepsTheContainer(t *testing.T) {
	for _, tc := range []struct{ in, prefix, base string }{
		{"abfss://lake@acct.dfs.core.windows.net/landed/customer.parquet", "abfss://lake@acct.dfs.core.windows.net/landed", "customer"},
		{"wasbs://lake@acct.blob.core.windows.net/customer.parquet", "wasbs://lake@acct.blob.core.windows.net", "customer"},
		{"s3://bucket/landed/customer.parquet?endpoint=http://localhost:9000", "s3://bucket/landed?endpoint=http://localhost:9000", "customer"},
	} {
		prefix, base, err := splitOutput(tc.in)
		if err != nil {
			t.Fatalf("%s: %v", tc.in, err)
		}
		if prefix != tc.prefix || base != tc.base {
			t.Errorf("%s: got %q %q, want %q %q", tc.in, prefix, base, tc.prefix, tc.base)
		}
	}
}

// The manifest records the location in the form it was given, which is the
// form artio-load's FileIO resolves; azblob://lake/... would name nothing.
func TestRecordedLocationKeepsTheAbfssForm(t *testing.T) {
	b := &blobSink{
		bucket: memblob.OpenBucket(nil),
		prefix: "landed/customer",
		origin: "abfss://lake@acct.dfs.core.windows.net",
		base:   "customer",
	}
	defer b.bucket.Close()
	for n, want := range map[int]string{
		0: "abfss://lake@acct.dfs.core.windows.net/landed/customer/customer.parquet",
		1: "abfss://lake@acct.dfs.core.windows.net/landed/customer/customer-00001.parquet",
	} {
		w, loc, err := b.Create(n)
		if err != nil {
			t.Fatal(err)
		}
		if loc != want {
			t.Errorf("shard %d recorded as %q, want %q", n, loc, want)
		}
		if _, err := w.Write([]byte("x")); err != nil {
			t.Fatal(err)
		}
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
	}
	if ok, _ := b.bucket.Exists(context.Background(), "landed/customer/customer-00001.parquet"); !ok {
		t.Fatal("the shard did not land under the key prefix")
	}
}

func TestMirrorPrefixKeepsTheContainer(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"abfss://lake@acct.dfs.core.windows.net/mirror/", "abfss://lake@acct.dfs.core.windows.net/mirror"},
		{"wasbs://lake@acct.blob.core.windows.net", "wasbs://lake@acct.blob.core.windows.net"},
		{"abfss://lake@acct.dfs.core.windows.net/m?domain=x", "abfss://lake@acct.dfs.core.windows.net/m?domain=x"},
		{"s3://bucket/mirror/", "s3://bucket/mirror"},
	} {
		if got := mirrorPrefix(tc.in); got != tc.want {
			t.Errorf("%s: got %q, want %q", tc.in, got, tc.want)
		}
	}
}

// One Vault value in either form serves the loader and the extract.
func TestPropsReadPairsOrJSON(t *testing.T) {
	kv := parseProps(" s3.endpoint=http://localhost:9000, s3.region=us-east-1 ,=junk")
	if kv["s3.endpoint"] != "http://localhost:9000" || kv["s3.region"] != "us-east-1" || len(kv) != 2 {
		t.Fatalf("pairs: %v", kv)
	}
	kv = parseProps(`{"adls.auth.shared-key.account.name":"acct","adls.auth.shared-key.account.key":"a,b=c"}`)
	if kv["adls.auth.shared-key.account.key"] != "a,b=c" {
		t.Fatalf("json: %v", kv)
	}
	if len(parseProps("  ")) != 0 {
		t.Fatal("blank props produced entries")
	}
	if q := s3QueryFromProps(`{"s3.endpoint":"http://localhost:9000","s3.path-style-access":"true"}`); !strings.Contains(q, "endpoint=") || !strings.Contains(q, "use_path_style=true") {
		t.Fatalf("s3 query from JSON props: %q", q)
	}
}

func TestADLSPropsMapOntoTheDriver(t *testing.T) {
	host := "acct.dfs.core.windows.net"
	for name, tc := range map[string]struct {
		props string
		host  string
		want  map[string]string
	}{
		"absent": {"", host, map[string]string{}},
		"shared key": {
			"adls.auth.shared-key.account.name=acct,adls.auth.shared-key.account.key=k1", host,
			map[string]string{"AZURE_STORAGE_ACCOUNT": "acct", "AZURE_STORAGE_KEY": "k1"},
		},
		"shared key without key is not half applied": {
			"adls.auth.shared-key.account.name=acct", host, map[string]string{},
		},
		"sas by host, leading ? dropped": {
			"adls.sas-token.acct.dfs.core.windows.net=?sv=1&sig=s,adls.sas-token.other.dfs.core.windows.net=no", host,
			map[string]string{"AZURE_STORAGE_SAS_TOKEN": "sv=1&sig=s"},
		},
		"sas keyed by the dfs host serves the blob host": {
			"adls.sas-token.acct.dfs.core.windows.net=sv=1", "acct.blob.core.windows.net",
			map[string]string{"AZURE_STORAGE_SAS_TOKEN": "sv=1"},
		},
		"plain sas": {
			"adls.sas-token=sv=2", host, map[string]string{"AZURE_STORAGE_SAS_TOKEN": "sv=2"},
		},
		"connection string by account": {
			"adls.connection-string.acct=AccountName=acct;AccountKey=x,adls.connection-string.other=no", host,
			map[string]string{"AZURE_STORAGE_CONNECTION_STRING": "AccountName=acct;AccountKey=x"},
		},
		"connection string for another account does not apply": {
			"adls.connection-string.other=no", host, map[string]string{},
		},
		"client id for the default credential": {
			"adls.client-id=cid", host, map[string]string{"AZURE_CLIENT_ID": "cid"},
		},
		"json": {
			`{"adls.auth.shared-key.account.name":"acct","adls.auth.shared-key.account.key":"k,1"}`, host,
			map[string]string{"AZURE_STORAGE_ACCOUNT": "acct", "AZURE_STORAGE_KEY": "k,1"},
		},
	} {
		got := adlsEnvFromProps(parseProps(tc.props), tc.host)
		if len(got) != len(tc.want) {
			t.Errorf("%s: got %v, want %v", name, got, tc.want)
			continue
		}
		for k, v := range tc.want {
			if got[k] != v {
				t.Errorf("%s: %s = %q, want %q", name, k, got[k], v)
			}
		}
	}
}

// A reference fills in what the environment lacks and leaves what it has,
// as ARTIO_S3_PROPS does for the AWS variables.
func TestADLSPropsDoNotOverrideTheEnvironment(t *testing.T) {
	for _, k := range []string{"AZURE_STORAGE_ACCOUNT", "AZURE_STORAGE_KEY", "AZURE_STORAGE_SAS_TOKEN", "AZURE_STORAGE_CONNECTION_STRING", "AZURE_STORAGEBLOB_CONNECTIONSTRING"} {
		t.Setenv(k, "")
		os.Unsetenv(k)
	}
	t.Setenv("AZURE_STORAGE_ACCOUNT", "ambient")
	t.Setenv("AZURE_STORAGE_SAS_TOKEN", "ambient-sas")
	setUnset(map[string]string{
		"AZURE_STORAGE_ACCOUNT":           "acct",
		"AZURE_STORAGE_KEY":               "k1",
		"AZURE_STORAGE_SAS_TOKEN":         "sv=1",
		"AZURE_STORAGE_CONNECTION_STRING": "cs",
	})
	// A shared key travels as a pair: the account the key belongs to, not
	// the one the environment happened to name.
	if os.Getenv("AZURE_STORAGE_ACCOUNT") != "acct" || os.Getenv("AZURE_STORAGE_KEY") != "k1" {
		t.Fatalf("shared key pair: account %q key set: %v", os.Getenv("AZURE_STORAGE_ACCOUNT"), os.Getenv("AZURE_STORAGE_KEY") != "")
	}
	if os.Getenv("AZURE_STORAGE_SAS_TOKEN") != "ambient-sas" {
		t.Fatal("the environment's SAS token was overridden")
	}
	if os.Getenv("AZURE_STORAGE_CONNECTION_STRING") != "cs" {
		t.Fatal("the connection string was not filled in")
	}

	t.Setenv("AZURE_STORAGE_KEY", "ambient-key")
	t.Setenv("AZURE_STORAGE_ACCOUNT", "ambient")
	setUnset(map[string]string{"AZURE_STORAGE_ACCOUNT": "acct", "AZURE_STORAGE_KEY": "k1"})
	if os.Getenv("AZURE_STORAGE_ACCOUNT") != "ambient" || os.Getenv("AZURE_STORAGE_KEY") != "ambient-key" {
		t.Fatal("an ambient shared key was overridden")
	}
}
