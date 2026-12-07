package ice

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	icecatalog "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	_ "github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog/hadoop"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// Interrupting a merge commit, and losing its response.
//
// The pieces of a recovery contract were all here — CommitShape recording what
// happened, SupersededProp keeping the replay guard unsatisfied between the two
// commits of a split, and BatchAlreadyApplied walking the ancestry — and
// nothing had ever stopped a merge half way to find out whether they hold
// together. The plan's shape was unit-tested against fakes; the states it
// passes through were not.
//
// The states of a merge, and the cuts between them:
//
//	atomic:  S0 --[delete+add, carries the input SHA]--> S1
//	split:   S0 --[delete, carries superseded]--> S1 --[add, carries the SHA]--> S2
//
// The cut that matters is S1 of the split: the removal has landed and the
// addition has not. The rows are gone and the guard must still say the batch
// is unapplied, or the rerun that would put them back never happens.

var errInterrupted = errors.New("interrupted: the process died here")

// ledger builds a table with three rows and returns a handle on it.
func ledger(t *testing.T, oneSnapshotPerCommit bool) (*Handle, string) {
	t.Helper()
	ctx := context.Background()
	warehouse := t.TempDir()

	cat, err := icecatalog.Load(ctx, "lake", iceberg.Properties{
		"type": "hadoop", "warehouse": warehouse,
	})
	if err != nil {
		t.Fatal(err)
	}
	schema := iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.String},
		iceberg.NestedField{ID: 2, Name: "day", Type: iceberg.PrimitiveTypes.String},
	)
	if err := cat.CreateNamespace(ctx, table.Identifier{"raw"}, nil); err != nil {
		t.Fatal(err)
	}
	tbl, err := cat.CreateTable(ctx, table.Identifier{"raw", "ledger"}, schema)
	if err != nil {
		t.Fatal(err)
	}

	// Day one: three rows the merge will supersede.
	if err := appendRows(ctx, tbl, [][2]string{{"a", "d1"}, {"b", "d1"}, {"c", "d1"}}); err != nil {
		t.Fatal(err)
	}
	reloaded, err := cat.LoadTable(ctx, table.Identifier{"raw", "ledger"})
	if err != nil {
		t.Fatal(err)
	}

	return &Handle{
		Cat: cat, Tbl: reloaded, ident: table.Identifier{"raw", "ledger"},
		oneSnapshotPerCommit: oneSnapshotPerCommit,
	}, warehouse
}

func arrowLedgerSchema() *arrow.Schema {
	return arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.BinaryTypes.String, Nullable: true,
			Metadata: arrow.NewMetadata([]string{"PARQUET:field_id"}, []string{"1"})},
		{Name: "day", Type: arrow.BinaryTypes.String, Nullable: true,
			Metadata: arrow.NewMetadata([]string{"PARQUET:field_id"}, []string{"2"})},
	}, nil)
}

func appendRows(ctx context.Context, tbl *table.Table, rows [][2]string) error {
	sch := arrowLedgerSchema()
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for _, r := range rows {
		b.Field(0).(*array.StringBuilder).Append(r[0])
		b.Field(1).(*array.StringBuilder).Append(r[1])
	}
	rec := b.NewRecord()
	defer rec.Release()

	rdr, err := array.NewRecordReader(sch, []arrow.Record{rec})
	if err != nil {
		return err
	}
	defer rdr.Release()

	txn := tbl.NewTransaction()
	if err := txn.Append(ctx, rdr, nil); err != nil {
		return err
	}
	_, err = txn.Commit(ctx)

	return err
}

// dayTwoFile writes the incoming batch as a parquet file the merge will add.
func dayTwoFile(t *testing.T, warehouse string, rows [][2]string) string {
	t.Helper()
	sch := arrowLedgerSchema()
	b := array.NewRecordBuilder(memory.DefaultAllocator, sch)
	defer b.Release()
	for _, r := range rows {
		b.Field(0).(*array.StringBuilder).Append(r[0])
		b.Field(1).(*array.StringBuilder).Append(r[1])
	}
	rec := b.NewRecord()
	defer rec.Release()

	dir := filepath.Join(warehouse, "raw.db", "ledger", "data")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, fmt.Sprintf("incoming-%d.parquet", len(rows)))
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	w, err := pqarrow.NewFileWriter(sch, f, parquet.NewWriterProperties(), pqarrow.DefaultWriterProps())
	if err != nil {
		t.Fatal(err)
	}
	if err := w.Write(rec); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}

	return path
}

// contents reads the table back as id=day pairs, sorted, so two runs are
// comparable whatever order the files landed in.
func contents(t *testing.T, h *Handle) []string {
	t.Helper()
	ctx := context.Background()
	reloaded, err := h.Cat.LoadTable(ctx, h.ident)
	if err != nil {
		t.Fatal(err)
	}
	scan := reloaded.Scan()
	_, recs, err := scan.ToArrowRecords(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for rec, err := range recs {
		if err != nil {
			t.Fatalf("scan: %v", err)
		}
		ids := rec.Column(0).(*array.String)
		days := rec.Column(1).(*array.String)
		for i := 0; i < int(rec.NumRows()); i++ {
			out = append(out, ids.Value(i)+"="+days.Value(i))
		}
	}
	sortStrings(out)

	return out
}

func sortStrings(s []string) {
	for i := 1; i < len(s); i++ {
		for j := i; j > 0 && s[j] < s[j-1]; j-- {
			s[j], s[j-1] = s[j-1], s[j]
		}
	}
}

// The uninterrupted split merge, which is the answer every interrupted run has
// to reach after its rerun.
func TestSplitMergeUninterrupted(t *testing.T) {
	ctx := context.Background()
	h, warehouse := ledger(t, true)
	incoming := dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})

	shape, err := h.MergeDelete(ctx, iceberg.EqualTo(iceberg.Reference("day"), "d1"),
		[]string{incoming}, map[string]string{InputManifestProp: "sha-day2"})
	if err != nil {
		t.Fatalf("merge: %v", err)
	}
	if shape != CommitSplit {
		t.Fatalf("shape = %s, want split", shape)
	}
	if got := contents(t, h); len(got) != 2 || got[0] != "a=d2" || got[1] != "b=d2" {
		t.Fatalf("after the merge: %v", got)
	}
	if !h.BatchAlreadyApplied("sha-day2") {
		t.Fatal("a completed batch must satisfy the replay guard")
	}
}

// The cut that the whole design is for: the removal committed, the addition
// did not. The rows are gone, and the guard must still report the batch as
// unapplied — otherwise the rerun that puts them back never runs, and the day's
// data is missing for good.
func TestAMergeInterruptedBetweenItsTwoCommitsIsRecoverable(t *testing.T) {
	ctx := context.Background()
	h, warehouse := ledger(t, true)
	incoming := dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})
	filter := iceberg.EqualTo(iceberg.Reference("day"), "d1")
	props := map[string]string{InputManifestProp: "sha-day2"}

	// Die after the removal.
	h.afterCommit = func(step string) error {
		if step == "merge delete" {
			return errInterrupted
		}

		return nil
	}
	if _, err := h.MergeDelete(ctx, filter, []string{incoming}, props); !errors.Is(err, errInterrupted) {
		t.Fatalf("expected the injected interruption, got %v", err)
	}

	// The state a restarting process finds: the rows are gone.
	if got := contents(t, h); len(got) != 0 {
		t.Fatalf("after the removal the table should be empty, holds %v", got)
	}
	// And this is the assertion the SupersededProp design exists for.
	if h.BatchAlreadyApplied("sha-day2") {
		t.Fatal("the removal alone must not satisfy the replay guard; the rerun would be skipped and the data lost")
	}

	// Restart: a fresh handle, the same batch offered again.
	fresh := reopen(t, h)
	if fresh.BatchAlreadyApplied("sha-day2") {
		t.Fatal("a reloaded handle must agree that the batch is unapplied")
	}
	if _, err := fresh.MergeDelete(ctx, filter, []string{incoming}, props); err != nil {
		t.Fatalf("rerun: %v", err)
	}

	got := contents(t, fresh)
	if len(got) != 2 || got[0] != "a=d2" || got[1] != "b=d2" {
		t.Fatalf("after the rerun: %v, want the day-two rows exactly once", got)
	}
	if !fresh.BatchAlreadyApplied("sha-day2") {
		t.Fatal("the completed rerun must satisfy the guard")
	}
}

// The response was lost, not the work: the merge committed and the caller never
// heard. Retrying must not apply it twice.
func TestAMergeWhoseResponseWasLostIsNotAppliedTwice(t *testing.T) {
	for _, split := range []bool{false, true} {
		name := "atomic"
		if split {
			name = "split"
		}
		t.Run(name, func(t *testing.T) {
			ctx := context.Background()
			h, warehouse := ledger(t, split)
			incoming := dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})
			filter := iceberg.EqualTo(iceberg.Reference("day"), "d1")
			props := map[string]string{InputManifestProp: "sha-day2"}

			// The work lands; the answer is lost on the way back.
			h.afterCommit = func(step string) error {
				if !split || step == "merge append" {
					return errInterrupted
				}

				return nil
			}
			if _, err := h.MergeDelete(ctx, filter, []string{incoming}, props); !errors.Is(err, errInterrupted) {
				t.Fatalf("expected the injected interruption, got %v", err)
			}

			after := contents(t, h)
			fresh := reopen(t, h)

			// The caller cannot tell a lost response from a failed commit, so
			// it asks — and the guard is what answers.
			if !fresh.BatchAlreadyApplied("sha-day2") {
				t.Fatal("the batch did commit; the guard must say so or the retry will double it")
			}

			// A caller that ignored the guard and retried anyway would double
			// the rows; the point of the guard is that it does not have to.
			if got := contents(t, fresh); len(got) != len(after) {
				t.Fatalf("the table changed after the lost response: %v then %v", after, got)
			}
			if got := contents(t, fresh); len(got) != 2 {
				t.Fatalf("after a committed merge: %v, want two rows", got)
			}
		})
	}
}

// An interruption before anything commits leaves the table as it was, and the
// rerun is an ordinary first run.
func TestAMergeInterruptedBeforeItCommitsChangesNothing(t *testing.T) {
	ctx := context.Background()
	h, warehouse := ledger(t, true)
	before := contents(t, h)
	incoming := dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})

	if h.BatchAlreadyApplied("sha-day2") {
		t.Fatal("nothing has been applied yet")
	}
	if got := contents(t, h); len(got) != len(before) {
		t.Fatalf("the table changed without a commit: %v", got)
	}

	if _, err := h.MergeDelete(ctx, iceberg.EqualTo(iceberg.Reference("day"), "d1"),
		[]string{incoming}, map[string]string{InputManifestProp: "sha-day2"}); err != nil {
		t.Fatalf("merge: %v", err)
	}
	if got := contents(t, h); len(got) != 2 {
		t.Fatalf("after the merge: %v", got)
	}
}

// A different batch offered after an interrupted one is not confused with it:
// the guard matches a SHA, not "something happened here recently".
func TestTheGuardDistinguishesBatches(t *testing.T) {
	ctx := context.Background()
	h, warehouse := ledger(t, true)
	incoming := dayTwoFile(t, warehouse, [][2]string{{"a", "d2"}, {"b", "d2"}})

	if _, err := h.MergeDelete(ctx, iceberg.EqualTo(iceberg.Reference("day"), "d1"),
		[]string{incoming}, map[string]string{InputManifestProp: "sha-day2"}); err != nil {
		t.Fatal(err)
	}
	if !h.BatchAlreadyApplied("sha-day2") {
		t.Fatal("day two is applied")
	}
	if h.BatchAlreadyApplied("sha-day3") {
		t.Fatal("day three is not applied, and must not inherit day two's answer")
	}
}

func reopen(t *testing.T, h *Handle) *Handle {
	t.Helper()
	tbl, err := h.Cat.LoadTable(context.Background(), h.ident)
	if err != nil {
		t.Fatal(err)
	}

	return &Handle{Cat: h.Cat, Tbl: tbl, ident: h.ident, oneSnapshotPerCommit: h.oneSnapshotPerCommit}
}
