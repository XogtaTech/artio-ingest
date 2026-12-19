package ice

import (
	"errors"
	"fmt"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
)

// Resolution without a catalog: what @table decides is a decision about a
// location the catalog reported, and a fake reports one just as well as a
// workspace does. The part that would need a real Unity workspace — that
// Unity assigns a managed table a location at all — is not a decision this
// code makes.

// fakeTableLocation is a table that knows where it lives.
type fakeTableLocation struct{ loc string }

func (f fakeTableLocation) Location() string { return strings.TrimRight(f.loc, "/") }

func (f fakeTableLocation) DataLocation() string { return f.Location() + "/data" }

func TestIsTablePrefix(t *testing.T) {
	for _, ok := range []string{"@table", " @table ", "@TABLE"} {
		if !IsTablePrefix(ok) {
			t.Errorf("%q was not read as the table-relative prefix", ok)
		}
	}
	for _, no := range []string{"", "s3://bucket/landed", "@tables", "table", "s3://b/@table"} {
		if IsTablePrefix(no) {
			t.Errorf("%q was read as the table-relative prefix", no)
		}
	}
}

func TestALiteralPrefixIsUnchanged(t *testing.T) {
	// The whole existing world takes this path, so it must survive resolution
	// untouched — including a prefix carrying object-store configuration in a
	// query string, which nothing here may reorganise.
	cases := map[string]string{
		"s3://bucket/landed":                            "s3://bucket/landed",
		"s3://bucket/landed/":                           "s3://bucket/landed",
		"file:///tmp/landed//":                          "file:///tmp/landed",
		"s3://bucket/landed?endpoint=http://minio:9000": "s3://bucket/landed?endpoint=http://minio:9000",
		"gs://bucket/landed":                            "gs://bucket/landed",
		"abfss://c@a.dfs.core.windows.net/landed":       "abfss://c@a.dfs.core.windows.net/landed",
		"/mnt/warehouse/landed/":                        "/mnt/warehouse/landed",
	}
	for in, want := range cases {
		got, err := LandingPrefix(in, fakeTableLocation{loc: "s3://elsewhere/db/tbl"})
		if err != nil {
			t.Fatalf("LandingPrefix(%q): %v", in, err)
		}
		if got != want {
			t.Errorf("LandingPrefix(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestTablePrefixResolvesUnderTheTablesOwnLocation(t *testing.T) {
	// The Unity case: Unity chose the location, the caller may not, and the
	// files have to land under it or the commit is refused.
	got, err := LandingPrefix("@table", fakeTableLocation{
		loc: "s3://unity-managed-0e3a/__unitystorage/catalogs/9f/tables/1c",
	})
	if err != nil {
		t.Fatalf("LandingPrefix: %v", err)
	}
	want := "s3://unity-managed-0e3a/__unitystorage/catalogs/9f/tables/1c/data"
	if got != want {
		t.Fatalf("resolved to %q, want %q", got, want)
	}
}

func TestTablePrefixTrimsTheCatalogsTrailingSlash(t *testing.T) {
	// Catalogs differ on whether they report one, and a doubled slash is a
	// different object key on S3 from the one the table's own writes use.
	got, err := LandingPrefix(" @table ", fakeTableLocation{loc: "s3://warehouse/db/tbl/"})
	if err != nil {
		t.Fatalf("LandingPrefix: %v", err)
	}
	if got != "s3://warehouse/db/tbl/data" {
		t.Fatalf("resolved to %q", got)
	}
}

func TestTablePrefixWithNoTableIsRefused(t *testing.T) {
	if _, err := LandingPrefix("@table", nil); err == nil {
		t.Fatal("@table resolved without a table")
	}
}

func TestTablePrefixNeedsALocationWorthWriting(t *testing.T) {
	for _, loc := range []string{"", "   ", "main.raw.customers", "file:warehouse/db", "hdfs:"} {
		_, err := LandingPrefix("@table", fakeTableLocation{loc: loc})
		if err == nil {
			t.Errorf("a table located at %q was accepted", loc)
			continue
		}
		if !strings.Contains(err.Error(), TablePrefix) {
			t.Errorf("refusal does not name the prefix that caused it: %v", err)
		}
	}
}

func TestALocalWarehouseLocationResolves(t *testing.T) {
	// Not every destination is object storage; the demo's own REST catalog
	// writes file:// and a plain path.
	for in, want := range map[string]string{
		"file:///tmp/warehouse/db/tbl": "file:///tmp/warehouse/db/tbl/data",
		"/tmp/warehouse/db/tbl":        "/tmp/warehouse/db/tbl/data",
		// A Hive Metastore spells a location on the default filesystem the
		// way Hadoop does, with no authority.
		"file:/warehouse/db.db/tbl":                  "file:/warehouse/db.db/tbl/data",
		"hdfs:/warehouse/tablespace/external/db/tbl": "hdfs:/warehouse/tablespace/external/db/tbl/data",
		"hdfs://nameservice1/warehouse/db/tbl":       "hdfs://nameservice1/warehouse/db/tbl/data",
	} {
		got, err := LandingPrefix("@table", fakeTableLocation{loc: in})
		if err != nil {
			t.Fatalf("LandingPrefix over %q: %v", in, err)
		}
		if got != want {
			t.Errorf("%q resolved to %q, want %q", in, got, want)
		}
	}
}

func TestIsTableNotFoundReadsEveryCatalogsPhrasing(t *testing.T) {
	// Only the REST catalog wraps the sentinel; the others phrase it their
	// own way, and this decides whether a missing table gets the message that
	// says what to do about it.
	notFound := []error{
		fmt.Errorf("load table main.raw.customers: %w", catalog.ErrNoSuchTable),
		errors.New("load table raw.t: NoSuchTableException: Table does not exist"),
		errors.New("EntityNotFoundException: Table not found"),
	}
	for _, err := range notFound {
		if !IsTableNotFound(err) {
			t.Errorf("not read as a missing table: %v", err)
		}
	}
	other := []error{
		nil,
		errors.New("403 Forbidden: PERMISSION_DENIED"),
		errors.New("dial tcp: connection refused"),
	}
	for _, err := range other {
		if IsTableNotFound(err) {
			t.Errorf("read as a missing table: %v", err)
		}
	}
}
