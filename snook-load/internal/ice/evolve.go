package ice

import (
	"context"
	"fmt"
	"os"
	"sort"
	"strings"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
	"github.com/apache/iceberg-go/catalog"
	"github.com/apache/iceberg-go/table"
)

// EvolveMode says what a run may do to the destination table's schema when the
// file carries a column the table does not have.
type EvolveMode string

const (
	// EvolveNone stops the run. The default, and the right default: a column
	// appearing upstream is usually news, and adding it to a governed table
	// without anyone deciding to is how a table acquires columns nobody
	// planned.
	EvolveNone EvolveMode = "none"

	// EvolveAdd adds the missing columns. Additive only, which is the change
	// Iceberg can make without rewriting data: existing rows read the new
	// column as null, and every reader that predates it keeps working.
	EvolveAdd EvolveMode = "add"

	// EvolveForce additionally permits changes Iceberg classes as
	// incompatible — a type that does not widen, a column becoming required.
	// Those can invalidate readers and, depending on the change, existing
	// data. It exists because sometimes the upstream really did change and
	// somebody has decided to follow it; it is not a better version of add.
	EvolveForce EvolveMode = "force"
)

// ParseEvolveMode reads the contract's setting.
func ParseEvolveMode(s string) (EvolveMode, error) {
	switch EvolveMode(strings.ToLower(strings.TrimSpace(s))) {
	case "", EvolveNone:
		return EvolveNone, nil
	case EvolveAdd:
		return EvolveAdd, nil
	case EvolveForce:
		return EvolveForce, nil
	default:
		return "", fmt.Errorf(
			"schema evolution %q is not one of none, add, force", s)
	}
}

// AddMissingColumns brings the table up to the written file's schema and
// reports the columns it added.
//
// The types come from the Parquet file rather than from the manifest's source
// descriptors, for the same reason table creation reads them there: the file is
// what is about to be committed, and a type derived from anything else can
// disagree with it. That also means this shares one conversion with Create, so
// a column added later is declared exactly as it would have been had the table
// been created with it.
//
// Adding nothing is success. The caller checks names; this only has to agree.
func AddMissingColumns(ctx context.Context, cat catalog.Catalog, ident, parquetPath string,
	mode EvolveMode) (added []string, err error) {
	if mode == EvolveNone {
		return nil, nil
	}

	local, ok := localFile(parquetPath)
	if !ok {
		return nil, fmt.Errorf(
			"cannot evolve %s from %s: the new columns' types are read from the "+
				"written file, and this one is not on a filesystem this process "+
				"can open. Add the columns to the table first, or land to a local "+
				"prefix", ident, parquetPath)
	}
	f, err := os.Open(local)
	if err != nil {
		return nil, fmt.Errorf("open %s to read its schema: %w", local, err)
	}
	defer f.Close()

	pf, err := file.NewParquetReader(f)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", parquetPath, err)
	}
	defer pf.Close()

	reader, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", parquetPath, err)
	}
	fileSchema, err := reader.Schema()
	if err != nil {
		return nil, fmt.Errorf("schema of %s: %w", parquetPath, err)
	}
	// Same conversion as Create, including the nanosecond downcast.
	want, err := table.ArrowSchemaToIcebergWithFreshIDs(fileSchema, true)
	if err != nil {
		return nil, fmt.Errorf("convert %s schema for iceberg: %w", parquetPath, err)
	}

	parts := strings.Split(ident, ".")
	if len(parts) < 2 {
		return nil, fmt.Errorf("table identifier %q is not namespace.table", ident)
	}
	tbl, err := cat.LoadTable(ctx, parts)
	if err != nil {
		return nil, fmt.Errorf("load %s: %w", ident, err)
	}

	have := map[string]bool{}
	for _, fld := range tbl.Schema().Fields() {
		have[strings.ToUpper(fld.Name)] = true
	}

	txn := tbl.NewTransaction()
	// caseSensitive false: the name check that sent us here is
	// case-insensitive, and a stricter comparison at this point would add a
	// second EMAIL beside an existing email.
	upd := txn.UpdateSchema(false, mode == EvolveForce)

	for _, fld := range want.Fields() {
		if have[strings.ToUpper(fld.Name)] {
			continue
		}
		// Always optional. A column the table has never had cannot be required:
		// every existing row would violate it, and Iceberg is right to refuse.
		// Under force it would be permitted and would still be wrong.
		// Chainable: the builder collects the changes and validates them all at
		// Commit, so a rejected column is reported there rather than here.
		upd = upd.AddColumn([]string{fld.Name}, fld.Type,
			"added by snook-load schema evolution", false, nil)
		added = append(added, fld.Name)
	}

	if len(added) == 0 {
		return nil, nil
	}
	if err := upd.Commit(); err != nil {
		return nil, fmt.Errorf("evolve %s: %w", ident, err)
	}
	if _, err := txn.Commit(ctx); err != nil {
		return nil, fmt.Errorf("commit schema change to %s: %w", ident, err)
	}
	sort.Strings(added)
	return added, nil
}
