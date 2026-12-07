package tokstage

import (
	"fmt"
	"sync/atomic"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-tokstage/fpe"
)

// Where the time in a tokenized extract actually goes.
//
// The cipher and the format-preserving wrapper around it are separate costs,
// and only one of them is worth optimising. Measuring them apart says which.

func BenchmarkFF1Only(b *testing.B) {
	f, err := fpe.New(key, 10)
	if err != nil {
		b.Fatal(err)
	}
	tweak := make([]byte, 32)
	// Nine digits, as a SIN or an SSN payload.
	x := []uint16{9, 6, 2, 7, 5, 2, 5, 8, 5}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := f.Encrypt(tweak, x); err != nil {
			b.Fatal(err)
		}
	}
}

func BenchmarkWholeValue(b *testing.B) {
	for _, tc := range []struct{ name, value string }{
		{"digits_with_separators", "962-75-2585"},
		{"phone", "+1-504-232-7936"},
		{"email_alnum", "farid.sato0@example.org"},
	} {
		b.Run(tc.name, func(b *testing.B) {
			s := stage(b2t(b), Column{Name: "c", Mode: ModeFPE})
			b.ResetTimer()
			for i := 0; i < b.N; i++ {
				if _, err := s.Apply("c", tc.value); err != nil {
					b.Fatal(err)
				}
			}
		})
	}
}

// A whole column at a time, which is how the pipeline calls it.
func BenchmarkColumn(b *testing.B) {
	s := stage(b2t(b), Column{Name: "ssn", Mode: ModeFPE})
	const n = 10000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("%03d-%02d-%04d", i%1000, i%100, i%10000)
		present[i] = true
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := s.ApplyColumn("ssn", values, present); err != nil {
			b.Fatal(err)
		}
	}
	b.ReportMetric(float64(n*b.N)/b.Elapsed().Seconds(), "values/s")
}

// stage() takes a *testing.T; benchmarks have a *testing.B. Rather than widen
// the helper's signature everywhere, adapt here.
func b2t(b *testing.B) *testing.T {
	b.Helper()
	return &testing.T{}
}

// FPE is pure CPU and every value is independent, so the question worth
// answering is whether it scales across cores — which is what the extract's
// transform stage does once it runs more than one batch at a time.
func BenchmarkColumnParallel(b *testing.B) {
	s := stage(b2t(b), Column{Name: "ssn", Mode: ModeFPE})
	const n = 2000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("%03d-%02d-%04d", i%1000, i%100, i%10000)
		present[i] = true
	}
	b.ResetTimer()
	var total int64
	b.RunParallel(func(pb *testing.PB) {
		local := int64(0)
		for pb.Next() {
			if _, err := s.ApplyColumn("ssn", values, present); err != nil {
				b.Fatal(err)
			}
			local += n
		}
		atomic.AddInt64(&total, local)
	})
	b.ReportMetric(float64(total)/b.Elapsed().Seconds(), "values/s")
}

// The text operators run on the same worker split as FF1 but are far cheaper;
// what they cost is the HMAC state, which is now built once per worker.
func BenchmarkPseudonymizeColumn(b *testing.B) {
	s := stage(b2t(b), Column{Name: "name", Class: "pii", Mode: ModePseudonymize})
	const n = 10000
	values := make([]string, n)
	present := make([]bool, n)
	for i := range values {
		values[i] = fmt.Sprintf("Person %d Surname-%d", i, i%977)
		present[i] = true
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := s.ApplyColumn("name", values, present); err != nil {
			b.Fatal(err)
		}
	}
	b.ReportMetric(float64(n*b.N)/b.Elapsed().Seconds(), "values/s")
}
