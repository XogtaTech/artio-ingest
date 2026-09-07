package ice

import (
	"context"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/parquet/file"
	iceio "github.com/apache/iceberg-go/io"
)

// A landed file is read for its schema wherever it landed: a local prefix
// directly, an object store through the FileIO registered for its scheme,
// with the catalog's properties. The store here is a fake scheme backed by a
// directory, so the dispatch is tested without a cloud.

// fakeStore serves fake://<root>/<key> from the directory named as the host.
type fakeStore struct{ root string }

func (f fakeStore) Open(name string) (iceio.File, error) {
	u, err := url.Parse(name)
	if err != nil {
		return nil, err
	}
	return os.Open(filepath.Join(f.root, strings.TrimPrefix(u.Path, "/")))
}

func (f fakeStore) Remove(name string) error { return nil }

var fakeStoreProps map[string]string

func init() {
	iceio.Register("fake", func(_ context.Context, parsed *url.URL, props map[string]string) (iceio.IO, error) {
		fakeStoreProps = props
		return fakeStore{root: "/" + parsed.Host}, nil
	})
}

func schemaOf(t *testing.T, f landedFile) []string {
	t.Helper()
	defer f.Close()
	pf, err := file.NewParquetReader(f)
	if err != nil {
		t.Fatalf("parquet reader: %v", err)
	}
	defer pf.Close()
	var names []string
	sc := pf.MetaData().Schema
	for i := 0; i < sc.NumColumns(); i++ {
		names = append(names, sc.Column(i).Name())
	}
	return names
}

func TestALandedFileOpensFromALocalPrefixOrItsFileURL(t *testing.T) {
	p := writeParquet(t, []arrow.Field{withID("a", "1"), withID("b", "2")})
	for _, landed := range []string{p, "file://" + p} {
		f, err := openLanded(context.Background(), nil, landed)
		if err != nil {
			t.Fatalf("%s: %v", landed, err)
		}
		if got := schemaOf(t, f); strings.Join(got, ",") != "a,b" {
			t.Fatalf("%s: columns %v", landed, got)
		}
	}
}

func TestALandedFileOnAnObjectStoreOpensThroughTheSchemesFileIO(t *testing.T) {
	// Before this, every "scheme://" was refused as not openable from here,
	// so -create-if-absent worked for a local copy only. Azure's abfss:// and
	// wasbs:// are registered by the same gocloud import as gs:// and s3://.
	p := writeParquet(t, []arrow.Field{withID("a", "1")})
	landed := "fake://" + strings.TrimPrefix(filepath.Dir(p), "/") + "/" + filepath.Base(p)
	props := map[string]string{"gcp.credentials-file": "/keys/sa.json", "adls.auth.shared-key.account.name": "acct"}
	f, err := openLanded(context.Background(), props, landed)
	if err != nil {
		t.Fatalf("%s: %v", landed, err)
	}
	if got := schemaOf(t, f); strings.Join(got, ",") != "a" {
		t.Fatalf("columns %v", got)
	}
	// The catalog's properties reach the FileIO, with the BigLake key
	// doubling as the GCS key as it does for the table's own FileIO — and
	// the caller's map is left alone.
	if fakeStoreProps["adls.auth.shared-key.account.name"] != "acct" || fakeStoreProps["gcs.keypath"] != "/keys/sa.json" {
		t.Fatalf("FileIO props: %v", fakeStoreProps)
	}
	if _, seeded := props["gcs.keypath"]; seeded {
		t.Fatal("the caller's properties were mutated")
	}
	for _, scheme := range []string{"abfss", "wasbs", "gs", "s3"} {
		if _, ok := localFile(scheme + "://c@a.dfs.core.windows.net/x.parquet"); ok {
			t.Fatalf("%s:// taken for a local path", scheme)
		}
	}
}

func TestALandedFileOnAnUnknownSchemeIsAnErrorNotAPanic(t *testing.T) {
	_, err := openLanded(context.Background(), nil, "tape://vault/x.parquet")
	if err == nil || !strings.Contains(err.Error(), "tape://vault/x.parquet") {
		t.Fatalf("unknown scheme: %v", err)
	}
}
