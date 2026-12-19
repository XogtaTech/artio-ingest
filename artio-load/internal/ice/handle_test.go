package ice

import (
	"fmt"
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// A Handle over metadata this test wrote, which is enough for every question
// the loader asks a table before it commits: where its data files go, and
// whether anything but the files themselves can name their columns. Both are
// answers the catalog hands over in the table's metadata, so a table parsed
// from metadata is the real thing here, not a stand-in for it.

// unityHandleTable is the branch table's schema as Unity reports it.
var unityHandleTable = []SchemaField{
	{ID: 7, Name: "branch_id"},
	{ID: 3, Name: "name"},
	{ID: 11, Name: "phone"},
}

// unityRoot is the shape of a Unity managed table's location: the metadata
// subtree, not the table's own directory.
const (
	unityTableDir = "abfss://demo@snookdemo.dfs.core.windows.net/root/tables/9c12d441-03fe-4693-9a96-a0705ddf69c1"
	unityLocation = unityTableDir + "/_iceberg"
)

func metadataJSON(location string, props string) string {
	return fmt.Sprintf(`{
	  "format-version": 2,
	  "table-uuid": "9c12d441-03fe-4693-9a96-a0705ddf69c1",
	  "location": %q,
	  "last-sequence-number": 0,
	  "last-updated-ms": 1757000000000,
	  "last-column-id": 11,
	  "current-schema-id": 0,
	  "schemas": [{"type": "struct", "schema-id": 0, "fields": [
	    {"id": 7, "name": "branch_id", "required": false, "type": "string"},
	    {"id": 3, "name": "name", "required": false, "type": "string"},
	    {"id": 11, "name": "phone", "required": false, "type": "string"}
	  ]}],
	  "default-spec-id": 0,
	  "partition-specs": [{"spec-id": 0, "fields": []}],
	  "last-partition-id": 999,
	  "default-sort-order-id": 0,
	  "sort-orders": [{"order-id": 0, "fields": []}],
	  "properties": {%s},
	  "snapshots": [],
	  "snapshot-log": [],
	  "metadata-log": [],
	  "refs": {}
	}`, location, props)
}

func handleFrom(t *testing.T, location, props string) *Handle {
	t.Helper()
	meta, err := table.ParseMetadataString(metadataJSON(location, props))
	if err != nil {
		t.Fatalf("parse the table metadata this test wrote: %v", err)
	}
	return &Handle{
		Tbl:   table.New(table.Identifier{"precheck", "branch"}, meta, location+"/metadata/v1.json", nil, nil),
		ident: table.Identifier{"precheck", "branch"},
	}
}

// suppressNameMapping puts the client in the state Open leaves it in for
// Unity, and puts it back afterwards: it is a package variable of iceberg-go,
// so a test that set it and walked away would change every test after it.
func suppressNameMapping(t *testing.T) {
	t.Helper()
	was := table.SuppressDefaultNameMapping
	table.SuppressDefaultNameMapping = true
	t.Cleanup(func() { table.SuppressDefaultNameMapping = was })
}

// unityLikeHandle is a managed table as Unity reports one: no name mapping,
// and the client not about to write one.
func unityLikeHandle(t *testing.T, extraProps map[string]string) *Handle {
	t.Helper()
	suppressNameMapping(t)
	props := fmt.Sprintf("%q: %q", table.WriteDataPathKey, unityTableDir)
	for k, v := range extraProps {
		props += fmt.Sprintf(", %q: %q", k, v)
	}
	return handleFrom(t, unityLocation, props)
}

// mappedHandle is a table that already carries a name mapping, which is every
// other catalog after its first commit.
func mappedHandle(t *testing.T) *Handle {
	t.Helper()
	suppressNameMapping(t)
	mapping := `[{\"field-id\": 7, \"names\": [\"branch_id\"]}, {\"field-id\": 3, \"names\": [\"name\"]}, {\"field-id\": 11, \"names\": [\"phone\"]}]`
	return handleFrom(t, "s3://warehouse/precheck/branch",
		fmt.Sprintf("%q: \"%s\"", table.DefaultNameMappingKey, mapping))
}

func TestDataFilesFollowTheTablesWriteDataPath(t *testing.T) {
	// Unity's managed table: location is the metadata subtree, and a commit
	// naming files under it is refused. write.data.path is where the table
	// says its data goes, so that is what the files follow.
	h := unityLikeHandle(t, nil)
	if got, want := h.Location(), unityLocation; got != want {
		t.Errorf("Location() = %q, want %q", got, want)
	}
	if got, want := h.DataLocation(), unityTableDir+"/data"; got != want {
		t.Errorf("DataLocation() = %q, want %q", got, want)
	}
	// And that is what -object-prefix @table lands under.
	landed, err := LandingPrefix(TablePrefix, h)
	if err != nil {
		t.Fatalf("LandingPrefix(@table): %v", err)
	}
	if want := unityTableDir + "/data"; landed != want {
		t.Errorf("LandingPrefix(@table) = %q, want %q", landed, want)
	}
}

func TestDataFilesFallBackToTheTablesOwnLocation(t *testing.T) {
	// A table that says nothing about where its data goes: /data under the
	// location, which is what every destination but Unity has always done.
	h := handleFrom(t, "s3://warehouse/precheck/branch/", "")
	if got, want := h.DataLocation(), "s3://warehouse/precheck/branch/data"; got != want {
		t.Errorf("DataLocation() = %q, want %q", got, want)
	}
	// A trailing slash on the property is the same answer as one without.
	h = handleFrom(t, "s3://warehouse/precheck/branch",
		fmt.Sprintf("%q: \"s3://elsewhere/tables/uuid/\"", table.WriteDataPathKey))
	if got, want := h.DataLocation(), "s3://elsewhere/tables/uuid/data"; got != want {
		t.Errorf("DataLocation() with a trailing slash = %q, want %q", got, want)
	}
}

func TestFieldIDsAreRequiredForEveryTable(t *testing.T) {
	// Whatever else could name a file's columns, the file carries the ids:
	// the spec expects them, and the name mapping is the fallback for files
	// written before the table existed.
	if !unityLikeHandle(t, nil).FileFieldIDsRequired() {
		t.Error("a table with no name mapping, and none coming, was said not to need field ids")
	}
	if !mappedHandle(t).FileFieldIDsRequired() {
		t.Error("a table that carries a name mapping was said not to need field ids in its files")
	}
	was := table.SuppressDefaultNameMapping
	table.SuppressDefaultNameMapping = false
	t.Cleanup(func() { table.SuppressDefaultNameMapping = was })
	if !handleFrom(t, "s3://warehouse/precheck/branch", "").FileFieldIDsRequired() {
		t.Error("a table whose name mapping is still coming was said not to need field ids in its files")
	}
	var none *Handle
	if none.FileFieldIDsRequired() {
		t.Error("no table at all was said to need field ids")
	}
}
