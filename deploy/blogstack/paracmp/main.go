// Read two Parquet files and show the same rows side by side.
//
// This is how a reader verifies the protection claim for themselves: the
// unprotected extract on the left, the protected extract on the right, same
// row ordinal, same columns.
package main

import (
	"flag"
	"fmt"
	"os"
	"strings"

	"context"
	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

func read(path string, cols []string, n int) (map[string][]string, error) {
	r, err := file.OpenParquetFile(path, false)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	pr, err := pqarrow.NewFileReader(r, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return nil, err
	}
	tbl, err := pr.ReadTable(context.Background())
	if err != nil {
		return nil, err
	}
	defer tbl.Release()

	out := map[string][]string{}
	for _, want := range cols {
		idx := -1
		for i := 0; i < int(tbl.NumCols()); i++ {
			if tbl.Schema().Field(i).Name == want {
				idx = i
				break
			}
		}
		if idx < 0 {
			out[want] = []string{"(column absent)"}
			continue
		}
		chunked := tbl.Column(idx).Data()
		var vals []string
		for _, arr := range chunked.Chunks() {
			for j := 0; j < arr.Len() && len(vals) < n; j++ {
				vals = append(vals, strings.TrimSpace(fmt.Sprint(arr.ValueStr(j))))
			}
		}
		out[want] = vals
	}
	return out, nil
}

func main() {
	a := flag.String("a", "", "unprotected parquet")
	b := flag.String("b", "", "protected parquet")
	colCSV := flag.String("cols", "", "comma-separated columns")
	n := flag.Int("n", 6, "rows to show")
	schemaOnly := flag.Bool("schema", false, "print the schema and exit")
	flag.Parse()

	if *schemaOnly {
		r, err := file.OpenParquetFile(*a, false)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		defer r.Close()
		pr, _ := pqarrow.NewFileReader(r, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
		sc, _ := pr.Schema()
		fmt.Println(sc.String())
		return
	}

	cols := strings.Split(*colCSV, ",")
	left, err := read(*a, cols, *n)
	if err != nil {
		fmt.Fprintln(os.Stderr, "a:", err)
		os.Exit(1)
	}
	right, err := read(*b, cols, *n)
	if err != nil {
		fmt.Fprintln(os.Stderr, "b:", err)
		os.Exit(1)
	}

	for _, c := range cols {
		fmt.Printf("\n%s\n%s\n", strings.ToUpper(c), strings.Repeat("=", 62))
		fmt.Printf("  %-26s  %-26s\n", "SOURCE (on-prem, clear)", "TARGET (landed, protected)")
		fmt.Printf("  %-26s  %-26s\n", strings.Repeat("-", 26), strings.Repeat("-", 26))
		for i := 0; i < *n && i < len(left[c]); i++ {
			r := ""
			if i < len(right[c]) {
				r = right[c][i]
			}
			fmt.Printf("  %-26s  %-26s\n", left[c][i], r)
		}
	}
	fmt.Println()
}
