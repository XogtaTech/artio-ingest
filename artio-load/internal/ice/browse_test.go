package ice

import (
	"context"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/parquet/file"
	iceio "github.com/xogtatech/artio-ingest/third_party/iceberg-go/io"
)

// A landed file is read for its schema wherever it landed: a local prefix
// directly, an object store through the FileIO registered for its scheme,
// with the catalog's properties. The store here is a fake scheme backed by a
// directory, so the dispatch is tested without a cloud.

// fakeStore serves fake://<root>/<key> from the directory named as the host.
type fakeStore struct{ root string }

func (f fakeStore) Open(_ context.Context, name string) (iceio.File, error) {
	u, err := url.Parse(name)
	if err != nil {
		return nil, err
	}
	return os.Open(filepath.Join(f.root, strings.TrimPrefix(u.Path, "/")))
}

func (f fakeStore) Remove(_ context.Context, name string) error { return nil }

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
	fakeStoreNeedsUnixPaths(t)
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

// OpenSource is the reading half of landing a batch under a table's own
// location: the bytes may be on this machine, or on the store the batch was
// landed on, which under @table is not the store the table is on.
func TestOpenSourceReadsAFileWhereverTheBatchHoldsIt(t *testing.T) {
	fakeStoreNeedsUnixPaths(t)
	p := writeParquet(t, []arrow.Field{withID("a", "1")})
	onDisk, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	elsewhere := "fake://" + strings.TrimPrefix(filepath.Dir(p), "/") + "/" + filepath.Base(p)

	for _, src := range []string{p, "file://" + p, elsewhere} {
		f, size, err := OpenSource(context.Background(), nil, src)
		if err != nil {
			t.Fatalf("OpenSource(%s): %v", src, err)
		}
		if size != onDisk.Size() {
			t.Errorf("%s: size %d, want %d", src, size, onDisk.Size())
		}
		body, err := io.ReadAll(f)
		_ = f.Close()
		if err != nil {
			t.Fatalf("%s: read: %v", src, err)
		}
		if int64(len(body)) != onDisk.Size() {
			t.Errorf("%s: read %d bytes of %d", src, len(body), onDisk.Size())
		}
	}
}

func TestOpenSourceOnAnUnreachableFileIsAnError(t *testing.T) {
	// Reported here rather than as an empty push: a file the batch claims and
	// no store has is a broken chain of custody, not a file to skip.
	if _, _, err := OpenSource(context.Background(), nil, "tape://vault/x.parquet"); err == nil {
		t.Fatal("an unknown scheme was opened")
	}
	if _, _, err := OpenSource(context.Background(), nil, filepath.Join(t.TempDir(), "absent.parquet")); err == nil {
		t.Fatal("a missing local file was opened")
	}
}

// fakeStoreNeedsUnixPaths skips a test that spells a local temporary path as
// fake://host/path: a Windows path has a drive letter, which a URL cannot
// carry there.
func fakeStoreNeedsUnixPaths(t *testing.T) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("fake:// URLs are built from Unix temporary paths")
	}
}
