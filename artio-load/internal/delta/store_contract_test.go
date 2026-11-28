//go:build delta

package delta

import (
	"context"
	"strings"
	"testing"
)

// What a Delta commit needs from the store underneath it.
//
// A Delta commit is "write version N of the log, and only if nobody else
// did". A filesystem can promise that with a lock file. S3 cannot promise it
// at all — a PUT is last-writer-wins, and two writers who both read version 4
// both write version 5 and one of them is gone — so the promise has to come
// from somewhere else, which is why an S3 table is refused without a DynamoDB
// log store to hold the mutual exclusion.
//
// That is the whole capability, and the thing that makes it a contract rather
// than a switch statement is what happens to a store nobody has thought about.
// A new scheme reaching a `default:` that guessed would be a table two writers
// could silently diverge; a new scheme reaching a refusal that names what is
// missing is an operator with something to act on. So the property asserted
// here is not "these schemes work" — it is that every scheme either has the
// primitive or is turned away, and none is quietly let through.
//
// Running it:
//
//	go test -tags delta ./internal/delta/
//
// Package-scoped, and not by preference. `go test -tags delta ./...` panics
// before any test runs — rivian/delta-go pulls arrow/go/v14 and the Iceberg
// path pulls arrow-go/v18, both register Flight.proto, and the second one
// wins by panicking. That is the reason for the build tag in the first place
// (see delta.go), and it means this contract cannot ride along on a full-tree
// test run: it has to be invoked on its own or it is never invoked at all.
func TestEveryStoreEitherHasTheCommitPrimitiveOrIsRefused(t *testing.T) {
	ctx := context.Background()

	for _, c := range []struct {
		name  string
		uri   string
		props map[string]string
		// refusedFor is what the refusal has to mention, so the operator is
		// told which capability is missing rather than that something failed.
		refusedFor string
	}{
		{
			name: "s3 without a log store is refused",
			uri:  "s3://bucket/warehouse/table",
			// S3 gives last-writer-wins and nothing else. Without the log
			// store there is no mutual exclusion to be had, and a commit that
			// went ahead would be one two writers could both win.
			refusedFor: "delta.log-store-table",
		},
		{
			name:       "google cloud storage is refused",
			uri:        "gs://bucket/warehouse/table",
			refusedFor: "unsupported",
		},
		{
			name:       "azure is refused",
			uri:        "abfss://container@account.dfs.core.windows.net/table",
			refusedFor: "unsupported",
		},
		{
			name:       "hdfs is refused",
			uri:        "hdfs://namenode:8020/warehouse/table",
			refusedFor: "unsupported",
		},
		{
			name:       "a scheme nobody has heard of is refused",
			uri:        "quux://somewhere/table",
			refusedFor: "unsupported",
		},
	} {
		t.Run(c.name, func(t *testing.T) {
			_, err := Open(ctx, c.uri, c.props)
			if err == nil {
				t.Fatalf("%s was opened for writing; a store with no mutual exclusion "+
					"must be refused, not attempted", c.uri)
			}
			if !strings.Contains(strings.ToLower(err.Error()), strings.ToLower(c.refusedFor)) {
				t.Errorf("refused with %q, which does not mention %q — an operator cannot "+
					"tell which capability is missing", err, c.refusedFor)
			}
		})
	}
}

// And the store that does have the primitive is not refused for lacking it.
// Without this the test above is satisfied by refusing everything.
func TestALocalStoreIsNotRefused(t *testing.T) {
	dir := t.TempDir()
	_, err := Open(context.Background(), dir, nil)
	if err == nil {
		return // opened; a lock file is all it needed
	}
	// There is no Delta table in the temp dir, so a "no table here" error is
	// the expected outcome. What must not appear is a refusal about the store
	// being unable to hold a commit.
	if strings.Contains(strings.ToLower(err.Error()), "unsupported") ||
		strings.Contains(err.Error(), "delta.log-store-table") {
		t.Errorf("a local path was refused for want of a commit primitive: %v", err)
	}
}
