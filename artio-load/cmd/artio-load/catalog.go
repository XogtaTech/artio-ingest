package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/xogtatech/artio-ingest/artio-load/internal/catalogprofile"
	"github.com/xogtatech/artio-ingest/artio-load/internal/ice"
	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// Reading a catalog, for whoever is choosing where a pipeline should land.
//
// The authoring UI used to offer a text box and nothing else, so a destination
// was correct or not only once a run had already read the whole source and
// tried to commit. What is already in the catalog, and what shape it is, are
// answerable before anyone commits to anything.

func runCatalog(args []string) int {
	fs := flag.NewFlagSet("catalog", flag.ContinueOnError)
	provider := fs.String("catalog-provider", "rest", "rest | polaris | unity | glue | biglake | sql | hive")
	uri := fs.String("catalog-uri", "", "catalog endpoint")
	namespace := fs.String("namespace", "", "list the tables in this namespace")
	tableName := fs.String("table", "", "report this table's columns (namespace.table)")
	applySecretMode := secretenv.AddFlags(fs)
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
	//
	// Read as a secret when they carry one (catalogPropsFromEnv): from
	// PUSHPARQ_CATALOG_PROPS_FILE, and from the plain variable only when the
	// operator opted in. Exit 1, not 2: artio-run reads 2 from this verb as
	// "too old to have it" and carries on, and a refused secret is not that.
	if err := applySecretMode(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	raw, err := catalogPropsFromEnv()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	props := parseProps(raw)
	if skip, err := ice.SkipVerify(props); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	} else if skip {
		fmt.Fprintln(os.Stderr, ice.SkipVerifyWarning(*uri))
	}

	// The provider's name as the contract spells it (polaris, unity are
	// REST by another name), normalised the way the loads normalise it.
	catalogType, props, err := catalogprofile.Iceberg(*provider, props)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	cat, err := ice.OpenCatalog(ctx, catalogType, *uri, props)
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
