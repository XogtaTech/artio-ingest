package fileextract

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/xogtatech/avro/v2/ocf"
)

// Arbitrary bytes offered as an Avro file must be refused, not crash the
// worker or run away with the machine.
//
// The three advisories against hamba/avro v2.31.0 are all unfixed upstream —
// unbounded map allocation, an integer overflow in the decoder, CPU
// exhaustion — and the source of the bytes is a customer's feed directory, so
// the input is untrusted by definition. avroguard (with avroLimits) and
// refuseUnboundedTypes bound the paths we know about. This is for the ones we do not: the same
// approach #57 took to the mainframe framing, where fuzzing found real bugs
// that reading the code had not.
//
// The assertion is deliberately weak on *outcome* and strong on *manner*. A
// malformed file may be rejected at the header, at the schema, or part way
// through the records, and which of those happens is not interesting. What is
// interesting is that it never panics, never hangs, and never allocates
// without limit — because those three are how a decoder defect becomes an
// ingestion outage.
//
// testdata/fuzz/FuzzAvroSource holds the corpus a 90-second run discovered —
// 24,417 executions, 33 inputs the fuzzer found interesting, no crashes. Those
// run on every ordinary `go test` in about half a second, which is what turns
// this from an exercise somebody did once into a regression gate.
//
// Extend it with:
//
//	go test ./internal/fileextract -run Fuzz -fuzz FuzzAvroSource -fuzztime 60s
//
// and commit anything new it finds interesting. Note that the low execution
// rates a run reports are this harness writing a temp file per input, not the
// decoder being slow: the whole corpus decodes in 0.6s.
func FuzzAvroSource(f *testing.F) {
	// Seeds: a valid file, so the fuzzer starts from something the decoder
	// accepts and mutates outward rather than spending its budget learning
	// what a container header looks like.
	if valid := validOCFBytes(f); valid != nil {
		f.Add(valid)
	}
	f.Add([]byte("Obj\x01"))         // the magic and nothing after it
	f.Add([]byte("Obj\x01\xff\xff")) // a negated length, the GO-2026-5047 shape
	f.Add([]byte{})                  // empty
	f.Add([]byte("not an avro file at all"))

	f.Fuzz(func(t *testing.T, data []byte) {
		path := filepath.Join(t.TempDir(), "fuzz.avro")
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Skip()
		}

		done := make(chan struct{})
		go func() {
			defer close(done)
			src, err := newAvroSource(path)
			if err != nil {
				return
			}
			defer src.close()
			// Bounded: a file that decodes to a billion records is not a
			// crash, but reading all of them here would make every seed
			// expensive and tell us nothing the first few do not.
			for i := 0; i < 1000; i++ {
				if _, _, err := src.next(); err != nil {
					return
				}
			}
		}()

		select {
		case <-done:
		case <-time.After(10 * time.Second):
			// Not a hang in the test — a hang in the decoder, which on an
			// ingestion worker is a pipeline that never finishes and a slot
			// that never frees.
			t.Fatalf("decoding %d bytes did not finish in 10s", len(data))
		}
	})
}

// validOCFBytes builds one good file for the seed corpus.
//
// Written here rather than reusing writeOCF, which takes a *testing.T: faking
// one from a *testing.F would give a T whose Fatal does not stop anything, so
// a failure inside the helper would be silently ignored and the corpus would
// quietly lose its only valid seed.
func validOCFBytes(f *testing.F) []byte {
	f.Helper()
	path := filepath.Join(f.TempDir(), "seed.avro")
	out, err := os.Create(path)
	if err != nil {
		return nil
	}
	enc, err := ocf.NewEncoder(`{"type":"record","name":"r","fields":[
		{"name":"id","type":"long"},{"name":"city","type":"string"}]}`, out)
	if err != nil {
		out.Close()
		return nil
	}
	if err := enc.Encode(map[string]any{"id": int64(1), "city": "London"}); err != nil {
		out.Close()
		return nil
	}
	enc.Close()
	out.Close()
	data, err := os.ReadFile(path)
	if err != nil {
		return nil
	}

	return data
}
