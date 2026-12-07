package main

import (
	"bytes"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/xogtatech/mainframeconv/config"
)

// strict_sign_overpunch set on this command's decode config reaches the
// Parquet writer on every decode path — the single stream and the parallel
// ranges, with the column path on — and is rejected there with canon's error,
// as it is in mainframeconv's other formats. Left off, the same record decodes
// leniently, as it always has.
func TestStrictOverpunchReachesTheExtractDecode(t *testing.T) {
	const cb = `       01  R.
           05  ID  PIC 9(2).
           05  U   PIC 9(3).
`
	// Record 2's U carries a positive overpunch on an unsigned field.
	data := []byte{
		0xF0, 0xF1, 0xF1, 0xF2, 0xF3,
		0xF0, 0xF2, 0xF1, 0xF2, 0xC3,
		0xF0, 0xF3, 0xF4, 0xF5, 0xF6,
	}
	path := filepath.Join(t.TempDir(), "r.dat")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	const want = `canon: field "U" (offset 2, 3 bytes): decode: unexpected sign overpunch (zone 0xC) on unsigned field`

	var mu sync.Mutex
	open := func(int) (io.WriteCloser, error) {
		mu.Lock()
		defer mu.Unlock()
		return nopCloser{&bytes.Buffer{}}, nil
	}
	for _, strict := range []bool{false, true} {
		cfg := config.Default()
		artioDecodeDefaults(&cfg)
		cfg.RecordFormat = config.FormatFixed
		cfg.StrictSignOverpunch = strict
		if !cfg.FastPath {
			t.Fatal("the column path is off; this test means to exercise it")
		}

		_, err := runDecode(cb, bytes.NewReader(data), open, true, 0, cfg)
		check := func(path string, err error) {
			t.Helper()
			switch {
			case strict && (err == nil || !strings.Contains(err.Error(), want)):
				t.Errorf("%s strict: err = %v, want %s", path, err, want)
			case !strict && err != nil:
				t.Errorf("%s lenient: %v", path, err)
			}
		}
		check("stream", err)
		_, err = runDecodeParallel(cb, path, open, true, 2, 5, cfg)
		check("parallel", err)
	}
}
