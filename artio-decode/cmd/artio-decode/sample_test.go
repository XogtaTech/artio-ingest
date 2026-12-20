package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/xogtatech/mainframeconv/config"
)

// countingReader records how many bytes were pulled through it.
type countingReader struct {
	r io.Reader
	n int
}

func (c *countingReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

func mustConfig(t *testing.T, opts map[string]string) config.Config {
	t.Helper()
	cfg, err := config.FromOptions(opts)
	if err != nil {
		t.Fatal(err)
	}
	return cfg
}

// A sample reads the records it asks for and stops near there: not the whole
// file. The streaming reader buffers 1 MiB, so a 16 MiB input read for three
// records must stop well short of its end.
func TestSampleBoundsTheRead(t *testing.T) {
	cb := "       01  REC.\n           05  A  PIC X(4).\n           05  B  PIC 9(2).\n"
	const total = 16 << 20
	for _, tc := range []struct {
		name string
		data []byte
		opts map[string]string
	}{
		{"fixed", bytes.Repeat([]byte{0xC1, 0xC2, 0xC3, 0xC4, 0xF1, 0xF2}, total/6), nil},
		{"rdw", bytes.Repeat([]byte{0x00, 0x0A, 0x00, 0x00, 0xC1, 0xC2, 0xC3, 0xC4, 0xF1, 0xF2}, total/10),
			map[string]string{"record_format": "V"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			in := &countingReader{r: bytes.NewReader(tc.data)}
			var out bytes.Buffer
			if err := writeJSON(&out, cb, in, mustConfig(t, tc.opts), 3); err != nil {
				t.Fatal(err)
			}
			var rows []map[string]any
			if err := json.Unmarshal(out.Bytes(), &rows); err != nil {
				t.Fatal(err)
			}
			if len(rows) != 3 || rows[0]["a"] != "ABCD" {
				t.Fatalf("rows: %v", rows)
			}
			if in.n >= len(tc.data)/4 {
				t.Errorf("read %d of %d bytes for 3 records", in.n, len(tc.data))
			}
		})
	}
}

// -emit json frames records through canon, so every framing option the
// Parquet path honours has to reach it. rdw_adjustment, is_rdw_big_endian and
// the record offsets were accepted and dropped: the RDW fixture failed with
// "short RDW record" and the offset fixture decoded its header bytes as data.
func TestEmitJSONHonoursFramingOptions(t *testing.T) {
	bin := buildCLI(t)
	for _, tc := range []struct {
		fixture string
		opts    []string
	}{
		{"rdw_le_adj", []string{"record_format=V", "is_rdw_big_endian=false", "rdw_adjustment=-4"}},
		{"rec_offsets", []string{"record_length=13", "record_start_offset=2", "record_end_offset=1"}},
	} {
		t.Run(tc.fixture, func(t *testing.T) {
			want := expectedRecords(t, tc.fixture)
			args := []string{
				"-copybook", filepath.Join("..", "..", "testdata", tc.fixture+".cpy"),
				"-data", filepath.Join("..", "..", "testdata", tc.fixture+".dat"),
				"-emit", "json",
			}
			for _, o := range tc.opts {
				args = append(args, "-O", o)
			}
			for _, limit := range []string{"0", "1"} {
				// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the buildCLI binary on testdata fixtures with literal -limit values, argv form, no shell
				out, err := exec.Command(bin, append(args, "-limit", limit)...).Output()
				if err != nil {
					t.Fatalf("-limit %s: %v (%s)", limit, err, stderrOf(err))
				}
				var got []any
				if err := json.Unmarshal(out, &got); err != nil {
					t.Fatal(err)
				}
				w := want
				if limit == "1" {
					w = want[:1]
				}
				if !reflect.DeepEqual(got, w) {
					t.Errorf("-limit %s:\n got  %v\n want %v", limit, got, w)
				}
			}
		})
	}
}

// file_start_offset/file_end_offset window the file for -emit json as they
// do for Parquet.
func TestEmitJSONHonoursFileOffsets(t *testing.T) {
	bin := buildCLI(t)
	dir := t.TempDir()
	src, err := os.ReadFile(filepath.Join("..", "..", "testdata", "rdw_be.dat"))
	if err != nil {
		t.Fatal(err)
	}
	framed := append(append([]byte("HEADER"), src...), []byte("TRL")...)
	data := filepath.Join(dir, "framed.dat")
	if err := os.WriteFile(data, framed, 0o644); err != nil {
		t.Fatal(err)
	}
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test-only: runs the buildCLI binary on framed.dat this test wrote to t.TempDir(), argv form, no shell
	out, err := exec.Command(bin,
		"-copybook", filepath.Join("..", "..", "testdata", "rdw_be.cpy"),
		"-data", data, "-emit", "json",
		"-O", "record_format=V", "-O", "file_start_offset=6", "-O", "file_end_offset=3",
	).Output()
	if err != nil {
		t.Fatalf("%v (%s)", err, stderrOf(err))
	}
	var got []any
	if err := json.Unmarshal(out, &got); err != nil {
		t.Fatal(err)
	}
	if want := expectedRecords(t, "rdw_be"); !reflect.DeepEqual(got, want) {
		t.Errorf("got  %v\nwant %v", got, want)
	}
}

func expectedRecords(t *testing.T, fixture string) []any {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "..", "testdata", fixture+".expected.json"))
	if err != nil {
		t.Fatal(err)
	}
	var exp struct {
		Records []any `json:"records"`
	}
	if err := json.Unmarshal(b, &exp); err != nil {
		t.Fatal(err)
	}
	return exp.Records
}

func stderrOf(err error) string {
	if ee, ok := err.(*exec.ExitError); ok {
		return strings.TrimSpace(string(ee.Stderr))
	}
	return ""
}
