package main

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
)

// A sample reads the records it asks for and no further: fixed framing by
// arithmetic on the layout, RDW by walking descriptors.
func TestReadRecordsBoundsTheRead(t *testing.T) {
	cb := "       01  REC.\n           05  A  PIC X(4).\n           05  B  PIC 9(2).\n"
	dir := t.TempDir()
	fixed := filepath.Join(dir, "fixed.dat")
	data := make([]byte, 6*1000)
	for i := range data {
		data[i] = byte('0' + i%10)
	}
	os.WriteFile(fixed, data, 0o644)
	f, _ := os.Open(fixed)
	defer f.Close()
	got, err := readRecords(f, cb, "fixed", 0, 3)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 18 {
		t.Fatalf("fixed: read %d bytes for 3 records of 6", len(got))
	}

	rdw := filepath.Join(dir, "rdw.dat")
	var buf []byte
	for i := 0; i < 50; i++ {
		rec := []byte("ABCD12")
		hdr := make([]byte, 4)
		binary.BigEndian.PutUint16(hdr, uint16(len(rec)+4))
		buf = append(append(buf, hdr...), rec...)
	}
	os.WriteFile(rdw, buf, 0o644)
	g, _ := os.Open(rdw)
	defer g.Close()
	got, err = readRecords(g, cb, "rdw", 0, 5)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 5*10 {
		t.Fatalf("rdw: read %d bytes for 5 records of 10", len(got))
	}
	// Asking for more than the file holds returns the file.
	h, _ := os.Open(rdw)
	defer h.Close()
	if got, _ = readRecords(h, cb, "rdw", 0, 500); len(got) != len(buf) {
		t.Fatalf("rdw past EOF: %d of %d bytes", len(got), len(buf))
	}
}
