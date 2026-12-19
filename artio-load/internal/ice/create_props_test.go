package ice

import (
	"context"
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	icecatalog "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/hadoop"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// A table this loader creates must be one Iceberg 1.3 — the Iceberg of
// Cloudera CDP 7.1.9 — and Hadoop 3.1's codecs can read: format version 2,
// and Snappy with v1 data pages for every file a commit writes on its own. tests/cdp-compat
// proves the reading; this holds the defaults it depends on, so an iceberg-go
// upgrade that moves either default fails here rather than on a cluster.
func TestACreatedTableIsOneCDPReads(t *testing.T) {
	ctx := context.Background()
	cat, err := icecatalog.Load(ctx, "lake", iceberg.Properties{
		"type": "hadoop", "warehouse": t.TempDir(),
	})
	if err != nil {
		t.Fatal(err)
	}
	schema := iceberg.NewSchema(0, iceberg.NestedField{
		ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64,
	})
	if err := Create(ctx, cat, "raw.created", schema); err != nil {
		t.Fatal(err)
	}
	tbl, err := cat.LoadTable(ctx, table.Identifier{"raw", "created"})
	if err != nil {
		t.Fatal(err)
	}
	if v := tbl.Metadata().FormatVersion(); v != 2 {
		t.Errorf("created at format version %d; Iceberg 1.3 reads up to 2", v)
	}
	props := tbl.Properties()
	for key, want := range map[string]string{
		table.ParquetCompressionKey: "snappy", table.DeleteParquetCompressionKey: "snappy",
		table.ParquetPageVersionKey: "1", table.DeleteParquetPageVersionKey: "1",
	} {
		if got := props[key]; got != want {
			t.Errorf("%s = %q, want %s", key, got, want)
		}
	}
}
