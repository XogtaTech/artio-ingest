package main

import (
	"context"
	"database/sql"
	"fmt"
	"io"
	"os"

	"github.com/jackc/pgx/v5/stdlib"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pgcopy"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// bulkRead is a faster way to read the same table, not a different kind of job.
//
// It used to be a subcommand called `snapshot`, which made an extraction
// technique look like a concept. It is not one: the contract has no snapshot —
// a full load is load.mode append with no watermark column — and nothing in the
// API or the UI could author one, so the whole subcommand was unreachable from
// the authoring path it exists to serve.
//
// What it is: Postgres COPY ... TO STDOUT (FORMAT binary), read through pgx's
// protocol connection, instead of scanning rows through database/sql. Same
// query, same rows, same stages, fewer conversions on the wire.
//
// The consistency claim that came with the old subcommand — "one statement, one
// consistent snapshot" — was never a difference: a plain SELECT is also one
// statement, and one MVCC view. Where consistency genuinely differs is
// -parallel, which issues one query per range and so reads N views. That is an
// argument about parallelism, not about this.
func bulkRead(ctx context.Context, db *sql.DB, query, outPath string, batch int,
	stages []pipeline.Transform) (int, []manifest.Field, error) {
	// Preflight: LIMIT 0 for column names and PG type names. The binary COPY
	// stream carries neither.
	pre, err := db.QueryContext(ctx, "SELECT * FROM ("+query+") artio_extract_b LIMIT 0")
	if err != nil {
		return 0, nil, fmt.Errorf("preflight: %w", err)
	}
	cts, err := pre.ColumnTypes()
	if err != nil {
		pre.Close()
		return 0, nil, fmt.Errorf("preflight types: %w", err)
	}
	cols := make([]pgcopy.Column, len(cts))
	for i, ct := range cts {
		cols[i] = pgcopy.Column{Name: ct.Name(), PGType: ct.DatabaseTypeName()}
	}
	pre.Close()

	pr, pw := io.Pipe()
	copyErr := make(chan error, 1)
	go func() {
		defer pw.Close()
		conn, err := db.Conn(ctx)
		if err != nil {
			copyErr <- err
			return
		}
		defer conn.Close()
		// SEAM: reaching the pgx protocol conn from database/sql. pgx/v5
		// stdlib: driverConn is *stdlib.Conn; .Conn() -> *pgx.Conn;
		// .PgConn().CopyTo(ctx, w, sql) streams the COPY payload.
		copyErr <- conn.Raw(func(driverConn any) error {
			pgxConn := driverConn.(*stdlib.Conn).Conn()
			_, err := pgxConn.PgConn().CopyTo(ctx, pw,
				"COPY (SELECT * FROM ("+query+") artio_extract_b) TO STDOUT (FORMAT binary)")
			return err
		})
	}()

	rows, _, derr := pgcopy.Decode(pr, cols, outPath, batch, stages)
	cerr := <-copyErr
	if derr != nil {
		return rows, nil, derr
	}
	if cerr != nil {
		return rows, nil, fmt.Errorf("copy: %w", cerr)
	}

	// The manifest's field descriptors come from the same place the ordinary
	// read takes them, not from the COPY column list.
	//
	// pgcopy reports what the binary stream carries — "varchar" — while the
	// driver reports "varchar(20)". The Parquet files are byte-identical either
	// way, but the descriptors feed the schema fingerprint, so the two paths
	// produced different fingerprints for the same table. Turning -bulk on for
	// an existing pipeline would then read as schema drift on a source that had
	// not changed, which is the same failure this platform already shipped once
	// when artio-ingest-api said "integer" and the extractor said "int4".
	fields, err := sqlextract.Schema(ctx, db, query)
	if err != nil {
		return rows, nil, fmt.Errorf("describe columns: %w", err)
	}
	return rows, fields, nil
}

// bulkAvailable reports whether -bulk can be honoured for this driver.
//
// Refused rather than silently ignored: a flag that quietly does nothing is how
// somebody concludes the fast path is no faster.
func bulkAvailable(driver string) error {
	if driver == "pgx" {
		return nil
	}
	fmt.Fprintln(os.Stderr,
		"-bulk is Postgres only (COPY ... FORMAT binary); other engines read "+
			"through the driver, which is the same rows at a different speed")
	return fmt.Errorf("bulk unsupported for driver %q", driver)
}
