package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/XogtaTech/snook-load/internal/ice"
)

// Reading a catalog, for whoever is choosing where a pipeline should land.
//
// The authoring UI used to offer a text box and nothing else, so a destination
// was correct or not only once a run had already read the whole source and
// tried to commit. What is already in the catalog, and what shape it is, are
// answerable before anyone commits to anything.

func runCatalog(args []string) int {
	fs := flag.NewFlagSet("catalog", flag.ContinueOnError)
	provider := fs.String("catalog-provider", "rest", "rest | glue | sql | hive")
	uri := fs.String("catalog-uri", "", "catalog endpoint")
	namespace := fs.String("namespace", "", "list the tables in this namespace")
	tableName := fs.String("table", "", "report this table's columns (namespace.table)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if *uri == "" {
		fmt.Fprintln(os.Stderr, "catalog requires -catalog-uri")
		return 2
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	// Catalog credentials arrive the way they do everywhere else: by reference,
	// through the environment, never on a command line where they would sit in
	// a process listing and a shell history.
	props := map[string]string{}
	if raw := os.Getenv("PUSHPARQ_CATALOG_PROPS"); raw != "" {
		if err := json.Unmarshal([]byte(raw), &props); err != nil {
			for _, kv := range strings.Split(raw, ",") {
				if k, v, ok := strings.Cut(kv, "="); ok {
					props[strings.TrimSpace(k)] = strings.TrimSpace(v)
				}
			}
		}
	}

	cat, err := ice.OpenCatalog(ctx, *provider, *uri, props)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}

	switch {
	case *tableName != "":
		fields, exists, err := ice.TableSchema(ctx, cat, *tableName)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		cols := make([]map[string]any, 0, len(fields))
		for _, f := range fields {
			cols = append(cols, map[string]any{
				"name": f.Name, "type": f.Type, "required": f.Required,
			})
		}
		return emit(map[string]any{
			"table": *tableName, "exists": exists, "columns": cols,
		})

	case *namespace != "":
		tables, err := ice.Tables(ctx, cat, *namespace)
		// A partial listing plus the reason beats neither.
		out := map[string]any{"namespace": *namespace, "tables": tables}
		if err != nil {
			out["detail"] = err.Error()
			out["complete"] = false
		} else {
			out["complete"] = true
		}
		return emit(out)

	default:
		names, err := ice.Namespaces(ctx, cat)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%v\n", err)
			return 1
		}
		return emit(map[string]any{"namespaces": names})
	}
}

func emit(v any) int {
	if err := json.NewEncoder(os.Stdout).Encode(v); err != nil {
		fmt.Fprintf(os.Stderr, "encode: %v\n", err)
		return 1
	}
	return 0
}
