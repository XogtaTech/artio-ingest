package hdfs

import (
	"net/url"
	"testing"
)

// Paths arrive in both forms — a full URI out of table metadata, and a bare
// path from a caller that already trimmed one — and both have to reach the
// same file. Getting this wrong is silent: the namenode is asked for a path
// beginning "hdfs:", which it treats as a relative name under the user's home
// directory rather than an error.
func TestPathsRoundTripThroughTheAuthority(t *testing.T) {
	f := &FS{authority: "nn:8020"}
	for _, c := range []struct{ in, want string }{
		{"hdfs://nn:8020/warehouse/db/t/metadata/v1.json", "/warehouse/db/t/metadata/v1.json"},
		{"/warehouse/db/t/metadata/v1.json", "/warehouse/db/t/metadata/v1.json"},
		{"hdfs://nn:8020", "/"},
		{"hdfs://nn:8020/", "/"},
	} {
		if got := f.trim(c.in); got != c.want {
			t.Errorf("trim(%q) = %q, want %q", c.in, got, c.want)
		}
	}
	if got := f.uri("/warehouse/db"); got != "hdfs://nn:8020/warehouse/db" {
		t.Errorf("uri = %q", got)
	}
	if got := f.trim(f.uri("/a/b")); got != "/a/b" {
		t.Errorf("round trip = %q", got)
	}
}

// A URI with no authority is the shape a cluster with a nameservice uses
// (hdfs:///warehouse). The namenode has to come from the properties then, and
// saying so beats connecting to nothing.
func TestANamenodeIsRequiredAndCanComeFromProperties(t *testing.T) {
	u, _ := url.Parse("hdfs:///warehouse")
	if _, err := New(u, map[string]string{}); err == nil {
		t.Fatal("a URI with no authority and no property must be refused")
	} else if got := err.Error(); got == "" || !contains(got, NamenodeProp) {
		t.Fatalf("the error should name %q, got %q", NamenodeProp, got)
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
