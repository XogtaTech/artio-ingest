// morprobe isolates one question: does a merge-on-read delete behave
// differently over files the table wrote itself versus files handed to it by
// AddFiles?
//
// snook-load is not involved. If both cases fail, merge-on-read deletes are
// broken generally; if only the AddFiles case fails, the guard in snook-load is
// describing the defect accurately.
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/iceberg-go"
	"github.com/apache/iceberg-go/catalog"
	"github.com/apache/iceberg-go/catalog/rest"
	"github.com/apache/iceberg-go/table"
)

const uri = "http://localhost:8181"

func schema() *iceberg.Schema {
	return iceberg.NewSchema(0,
		iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64},
		iceberg.NestedField{ID: 2, Name: "note", Type: iceberg.PrimitiveTypes.String},
	)
}

func arrowBatch(ids []int64, notes []string) arrow.Record {
	sc := arrow.NewSchema([]arrow.Field{
		{Name: "id", Type: arrow.PrimitiveTypes.Int64, Nullable: true},
		{Name: "note", Type: arrow.BinaryTypes.String, Nullable: true},
	}, nil)
	b := array.NewRecordBuilder(memory.DefaultAllocator, sc)
	defer b.Release()
	b.Field(0).(*array.Int64Builder).AppendValues(ids, nil)
	b.Field(1).(*array.StringBuilder).AppendValues(notes, nil)
	return b.NewRecord()
}

func rowsIn(ctx context.Context, tbl *table.Table) (int, error) {
	_, recs, err := tbl.Scan().ToArrowRecords(ctx)
	if err != nil {
		return 0, err
	}
	n := 0
	for rec, err := range recs {
		if err != nil {
			return 0, err
		}
		n += int(rec.NumRows())
	}
	return n, nil
}

func run(ctx context.Context, cat catalog.Catalog, name string, useAddFiles bool,
	parquetPath, formatVersion string) error {
	ident := table.Identifier{"raw", name}
	_ = cat.DropTable(ctx, ident)

	tbl, err := cat.CreateTable(ctx, ident, schema(),
		catalog.WithProperties(iceberg.Properties{
			"format-version":    formatVersion,
			"write.delete.mode": "merge-on-read",
		}))
	if err != nil {
		return fmt.Errorf("create: %w", err)
	}

	// Five rows in, by whichever route this case is testing.
	if useAddFiles {
		txn := tbl.NewTransaction()
		if err := txn.AddFiles(ctx, []string{parquetPath}, nil, false); err != nil {
			return fmt.Errorf("add files: %w", err)
		}
		if tbl, err = txn.Commit(ctx); err != nil {
			return fmt.Errorf("commit add: %w", err)
		}
	} else {
		rec := arrowBatch([]int64{1, 2, 3, 4, 5}, []string{"a", "b", "c", "d", "e"})
		defer rec.Release()
		txn := tbl.NewTransaction()
		rdr, _ := array.NewRecordReader(rec.Schema(), []arrow.Record{rec})
		defer rdr.Release()
		if err := txn.Append(ctx, rdr, nil); err != nil {
			return fmt.Errorf("append: %w", err)
		}
		if tbl, err = txn.Commit(ctx); err != nil {
			return fmt.Errorf("commit append: %w", err)
		}
	}

	before, err := rowsIn(ctx, tbl)
	if err != nil {
		return fmt.Errorf("scan before: %w", err)
	}

	// Now delete two of them, merge-on-read.
	txn := tbl.NewTransaction()
	filter := iceberg.NewOr(
		iceberg.EqualTo(iceberg.Reference("id"), int64(2)),
		iceberg.EqualTo(iceberg.Reference("id"), int64(4)))
	if err := txn.Delete(ctx, filter, nil); err != nil {
		return fmt.Errorf("delete: %w", err)
	}
	tbl, err = txn.Commit(ctx)
	if err != nil {
		return fmt.Errorf("commit delete: %w", err)
	}

	after, err := rowsIn(ctx, tbl)
	if err != nil {
		return fmt.Errorf("scan after: %w", err)
	}

	route := "Append (table wrote it)"
	if useAddFiles {
		route = "AddFiles (handed over)"
	}
	route = "v" + formatVersion + "  " + route
	verdict := "FAIL — the delete removed nothing"
	if after == 3 {
		verdict = "PASS — two rows removed"
	} else if after != before {
		verdict = fmt.Sprintf("removed %d", before-after)
	}
	fmt.Printf("%-38s  before=%d after=%d  %s\n", route, before, after, verdict)
	return nil
}

func main() {
	ctx := context.Background()
	cat, err := rest.NewCatalog(ctx, "probe", uri)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	parquet := os.Args[1]

	for _, fv := range []string{"2", "3"} {
		if err := run(ctx, cat, "probe_native_v"+fv, false, parquet, fv); err != nil {
			fmt.Fprintf(os.Stderr, "v%s native: %v\n", fv, err)
		}
		if err := run(ctx, cat, "probe_added_v"+fv, true, parquet, fv); err != nil {
			fmt.Fprintf(os.Stderr, "v%s addfiles: %v\n", fv, err)
		}
	}
}
