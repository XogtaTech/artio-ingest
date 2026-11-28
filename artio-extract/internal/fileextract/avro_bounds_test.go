package fileextract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/hamba/avro/v2"
	"github.com/hamba/avro/v2/ocf"
)

func writeOCF(t *testing.T, schema string, recs []map[string]any) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "f.avro")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	enc, err := ocf.NewEncoder(schema, f)
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range recs {
		if err := enc.Encode(r); err != nil {
			t.Fatal(err)
		}
	}
	if err := enc.Close(); err != nil {
		t.Fatal(err)
	}
	f.Close()
	return path
}

// The ordinary case still reads.
func TestAvroTabularRecordsAreRead(t *testing.T) {
	path := writeOCF(t, `{"type":"record","name":"r","fields":[
		{"name":"id","type":"long"},{"name":"city","type":"string"}]}`,
		[]map[string]any{{"id": int64(1), "city": "London"}})
	src, err := newAvroSource(path)
	if err != nil {
		t.Fatalf("a plain record must still be readable: %v", err)
	}
	defer src.close()
	if got := src.columns(); len(got) != 2 {
		t.Fatalf("columns = %v", got)
	}
}

// A map reaches the one decoder in this library that does not bound the count
// it reads from the block header (GO-2026-5048), and a negative length in that
// header becomes an enormous positive one (GO-2026-5047). Neither is fixed
// upstream, so the schema is refused before a record is decoded.
func TestAvroMapSchemaIsRefused(t *testing.T) {
	path := writeOCF(t, `{"type":"record","name":"r","fields":[
		{"name":"id","type":"long"},
		{"name":"tags","type":{"type":"map","values":"string"}}]}`,
		[]map[string]any{{"id": int64(1), "tags": map[string]any{"a": "b"}}})
	_, err := newAvroSource(path)
	if err == nil {
		t.Fatal("a map-typed field was accepted")
	}
	if !strings.Contains(err.Error(), "map") {
		t.Fatalf("refused for the wrong reason: %v", err)
	}
}

// A map nested inside an array inside a union is the same hazard wearing a
// disguise, so the walk goes through all three.
func TestAvroMapNestedInsideOtherTypesIsRefused(t *testing.T) {
	for _, schema := range []string{
		`{"type":"record","name":"r","fields":[{"name":"a","type":{"type":"array","items":{"type":"map","values":"string"}}}]}`,
		`{"type":"record","name":"r","fields":[{"name":"u","type":["null",{"type":"map","values":"long"}]}]}`,
		`{"type":"record","name":"r","fields":[{"name":"n","type":{"type":"record","name":"inner","fields":[{"name":"m","type":{"type":"map","values":"string"}}]}}]}`,
	} {
		s, err := avro.Parse(schema)
		if err != nil {
			t.Fatalf("parse: %v", err)
		}
		if err := refuseUnboundedTypes(s, 0); err == nil {
			t.Errorf("a nested map was accepted: %s", schema)
		}
	}
}

// The bounds the library does honour are set rather than left at their
// defaults, so an array or a byte slice cannot be declared arbitrarily large.
func TestAvroAllocationBoundsAreSet(t *testing.T) {
	if avroLimits == nil {
		t.Fatal("no decoder configuration is applied")
	}
}
