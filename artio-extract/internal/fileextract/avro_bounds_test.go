package fileextract

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/xogtatech/avro/v2"
	"github.com/xogtatech/avro/v2/ocf"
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

// The decoder is the guarded one with explicit limits, not the library's
// container reader on its defaults.
func TestAvroAllocationBoundsAreSet(t *testing.T) {
	if avroLimits.MaxValueBytes == 0 || avroLimits.MaxBlockBytes == 0 || avroLimits.MaxItems == 0 {
		t.Fatalf("limits left to defaults: %+v", avroLimits)
	}
}

// hostileOCF is a valid header for schema followed by one block whose
// contents are payload, built by hand because no encoder will write these.
func hostileOCF(t *testing.T, schema string, count int64, payload []byte) string {
	t.Helper()
	zz := func(v int64) []byte {
		u := uint64(v<<1) ^ uint64(v>>63)
		var out []byte
		for u >= 0x80 {
			out = append(out, byte(u)|0x80)
			u >>= 7
		}
		return append(out, byte(u))
	}
	sync := make([]byte, 16)
	var b []byte
	b = append(b, "Obj\x01"...)
	b = append(b, zz(1)...)
	b = append(b, zz(11)...)
	b = append(b, "avro.schema"...)
	b = append(b, zz(int64(len(schema)))...)
	b = append(b, schema...)
	b = append(b, zz(0)...)
	b = append(b, sync...)
	b = append(b, zz(count)...)
	b = append(b, zz(int64(len(payload)))...)
	b = append(b, payload...)
	b = append(b, sync...)
	path := filepath.Join(t.TempDir(), "hostile.avro")
	if err := os.WriteFile(path, b, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// The shapes the advisories describe, plus a block that declares 2^62
// records. Each is a prompt error here, decided before hamba decodes a byte.
func TestAvroHostileFilesAreRefusedPromptly(t *testing.T) {
	const rec = `{"type":"record","name":"r","fields":[{"name":"a","type":{"type":"array","items":"long"}}]}`
	const str = `{"type":"record","name":"r","fields":[{"name":"s","type":"string"}]}`
	cases := map[string]string{
		// GO-2026-5046: an array block count of 2^62, then nothing.
		"huge array count": hostileOCF(t, rec, 1, []byte{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01}),
		// GO-2026-5047: MinInt64 as an array block count.
		"MinInt64 array count": hostileOCF(t, rec, 1, []byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01}),
		// A string length prefix of 2^62.
		"huge string length": hostileOCF(t, str, 1, []byte{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01}),
		// A block that promises 2^62 records.
		"huge record count": hostileOCF(t, str, 1<<62, []byte{0}),
	}
	for name, path := range cases {
		t.Run(name, func(t *testing.T) {
			done := make(chan error, 1)
			go func() {
				src, err := newAvroSource(path)
				if err == nil {
					_, _, err = src.next()
					src.close()
				}
				done <- err
			}()
			select {
			case err := <-done:
				if err == nil {
					t.Fatal("a hostile file was read")
				}
			case <-time.After(5 * time.Second):
				t.Fatal("a hostile file hung the reader")
			}
		})
	}
}
