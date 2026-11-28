package ingest

import (
	"context"
	"testing"
)

// BenchmarkRewriteDrop measures what a merge rewrite allocates for a file much
// larger than one record batch — the case the streaming change exists for.
//
// The number that matters is B/op relative to the decoded size of the file, not
// the nanoseconds. Before streaming, the rewrite held the whole decoded table
// and then a second filtered copy of it; the working set is now one batch.
func BenchmarkRewriteDrop(b *testing.B) {
	data := buildParquet(&testing.T{}, 1, 300_000)
	ks := keySet([]string{"id"}, "5", "150000", "299999")
	b.SetBytes(int64(len(data)))
	b.ResetTimer()
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		if _, _, _, err := RewriteDrop(context.Background(), data, ks); err != nil {
			b.Fatal(err)
		}
	}
}
