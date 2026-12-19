package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"github.com/apache/arrow-go/v18/parquet/file"
)

// A copybook group is written as one top-level column per leaf, named by its
// path, and the manifest lists exactly the columns the file holds — the same
// names, in the same order. Before, the file nested the group in a struct
// while the manifest listed its leaves flat, so artio-load refused every such
// batch ("input columns not on table"). A group that OCCURS is not here: it
// stays one list column, which TestLayoutFingerprintsOfTheCorpusAreUnchanged
// covers through odo.cpy.
func TestAnUnloadedGroupIsColumnsTheManifestNames(t *testing.T) {
	dir := t.TempDir()
	out := filepath.Join(dir, "og.parquet")
	if rc := runUnload([]string{
		"-copybook", "../../../artio-decode/testdata/occurs_group.cpy",
		"-data", "../../../artio-decode/testdata/occurs_group.dat",
		"-table", "raw.og", "-out", out,
	}); rc != 0 {
		t.Fatalf("unload exited %d", rc)
	}
	m := loadManifest(t, out+".manifest.json")
	var listed []string
	for _, f := range m.Schema.Fields {
		listed = append(listed, f.Name)
	}

	f, err := os.Open(out)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	r, err := file.NewParquetReader(f)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	root := r.MetaData().Schema.Root()
	var written []string
	for i := 0; i < root.NumFields(); i++ {
		written = append(written, root.Field(i).Name())
	}

	want := []string{"og_id", "og_addr_og_street", "og_addr_og_zip", "og_codes", "og_amts"}
	if !reflect.DeepEqual(written, want) {
		t.Errorf("file columns %v, want %v", written, want)
	}
	if !reflect.DeepEqual(listed, written) {
		t.Errorf("manifest lists %v, the file holds %v", listed, written)
	}
}
