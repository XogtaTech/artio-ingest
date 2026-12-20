package main

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"os"

	"github.com/jackc/pgx/v5"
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
// query, same rows, same stages, same reader (sqlextract's, fed by pgcopy), so
// the same Parquet.
//
// The consistency claim that came with the old subcommand — "one statement, one
// consistent snapshot" — was never a difference: a plain SELECT is also one
// statement, and one MVCC view. Where consistency genuinely differs is
// -parallel, which issues one query per range and so reads N views. That is an
// argument about parallelism, not about this.
//
// Shutdown. The COPY runs in a goroutine writing into a pipe that the decoder
// reads. This used to deadlock — "all goroutines are asleep" — on any query
// with a column the decoder refused (interval, any array): the decoder
// returned without reading the pipe, the COPY goroutine blocked writing into
// it, and bulkRead blocked waiting for the COPY goroutine. Now every way out of
// the decoder closes the pipe with its error, which fails the COPY goroutine's
// next write, and cancels the context, which stops a COPY that is waiting on the
// server; only then is the goroutine waited for. The COPY goroutine closes the
// pipe with its own error, so a COPY that fails mid-stream is reported as
// itself, not as a truncated stream.
func bulkRead(ctx context.Context, db *sql.DB, query, outPath string, batch int,
	stages []pipeline.Transform) (int, []manifest.Field, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	// One connection for the describe and the COPY: the types the stream is
	// decoded by are the types that connection reported.
	conn, err := db.Conn(ctx)
	if err != nil {
		return 0, nil, fmt.Errorf("connect: %w", err)
	}
	defer conn.Close()

	// Preflight, LIMIT 0: the column types database/sql reports, which decide
	// the Parquet schema exactly as the ordinary read decides it.
	pre, err := conn.QueryContext(ctx, "SELECT * FROM ("+query+") artio_extract_b LIMIT 0") // #nosec G202 -- query is runSQL's effQ: the the -query SQL (or SELECT * FROM -from-table) the contract author supplies, run under the author's own DB credentials (ADR-0004, artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md); the only text added to it is a watermark bound rendered by columnBound
	if err != nil {
		return 0, nil, fmt.Errorf("preflight: %w", err)
	}
	cts, err := pre.ColumnTypes()
	pre.Close()
	if err != nil {
		return 0, nil, fmt.Errorf("preflight types: %w", err)
	}

	// The column OIDs and the output function of each non-native type, which
	// the binary stream carries neither of.
	var cols []pgcopy.Column
	var copySQL string
	err = conn.Raw(func(driverConn any) error {
		var err error
		cols, err = describeCopy(ctx, driverConn.(*stdlib.Conn).Conn(), query)
		if err != nil {
			return err
		}
		if len(cols) != len(cts) {
			return fmt.Errorf("%d columns, preflight reported %d", len(cols), len(cts))
		}
		copySQL, err = pgcopy.CopySQL(query, cols)
		return err
	})
	if err != nil {
		return 0, nil, fmt.Errorf("describe: %w", err)
	}

	pr, pw := io.Pipe()
	copyErr := make(chan error, 1)
	go func() {
		// SEAM: reaching the pgx protocol conn from database/sql. pgx/v5
		// stdlib: driverConn is *stdlib.Conn; .Conn() -> *pgx.Conn;
		// .PgConn().CopyTo(ctx, w, sql) streams the COPY payload.
		err := conn.Raw(func(driverConn any) error {
			pgxConn := driverConn.(*stdlib.Conn).Conn()
			_, err := pgxConn.PgConn().CopyTo(ctx, pw, copySQL)
			return err
		})
		// nil closes the pipe cleanly (the decoder sees the stream end); an
		// error is what the decoder sees instead.
		pw.CloseWithError(err)
		copyErr <- err
	}()

	rows, derr := pgcopy.Decode(pr, cols, cts, outPath, batch, stages)
	// Whichever way the decoder stopped, the COPY goroutine must not be left
	// writing into a pipe nobody reads, or waiting on a server nobody listens
	// to: its next write fails with the decoder's error, and the cancel
	// interrupts a wait on the server.
	if derr != nil {
		pr.CloseWithError(derr)
		cancel()
	} else {
		pr.Close()
	}
	cerr := <-copyErr
	switch {
	case derr == nil && cerr != nil:
		return rows, nil, fmt.Errorf("copy: %w", cerr)
	case derr != nil && cerr != nil && cerr != derr && errors.Is(derr, cerr):
		// The COPY failed first and the decoder only saw the stream stop:
		// the COPY's error is the cause.
		return rows, nil, fmt.Errorf("copy: %w", cerr)
	case derr != nil:
		return rows, nil, derr
	}

	// The manifest's field descriptors come from the same place the ordinary
	// read takes them, not from the COPY column list.
	//
	// pgcopy used to report what the binary stream carries — "varchar" — while
	// the driver reports "varchar(20)". The descriptors feed the schema
	// fingerprint, so the two paths produced different fingerprints for the same
	// table. Turning -bulk on for an existing pipeline would then read as schema
	// drift on a source that had not changed, which is the same failure this
	// platform already shipped once when artio-ingest-api said "integer" and the
	// extractor said "int4".
	fields, err := sqlextract.Schema(ctx, db, query)
	if err != nil {
		return rows, nil, fmt.Errorf("describe columns: %w", err)
	}
	return rows, fields, nil
}

// describeCopy reports each result column's type OID, and for every type the
// COPY stream will carry as text, the output function that renders it.
func describeCopy(ctx context.Context, c *pgx.Conn, query string) ([]pgcopy.Column, error) {
	sd, err := c.PgConn().Prepare(ctx, "", "SELECT * FROM ("+query+") artio_extract_b", nil)
	if err != nil {
		return nil, err
	}
	cols := make([]pgcopy.Column, len(sd.Fields))
	var other []uint32
	for i, f := range sd.Fields {
		cols[i] = pgcopy.Column{Name: f.Name, OID: f.DataTypeOID}
		if !pgcopy.Native(f.DataTypeOID) {
			other = append(other, f.DataTypeOID)
		}
	}
	if len(other) == 0 {
		return cols, nil
	}
	rows, err := c.Query(ctx, pgcopy.OutputFunctionsSQL, other)
	if err != nil {
		return nil, fmt.Errorf("output functions: %w", err)
	}
	out := map[uint32]string{}
	for rows.Next() {
		var oid uint32
		var fn string
		if err := rows.Scan(&oid, &fn); err != nil {
			rows.Close()
			return nil, fmt.Errorf("output functions: %w", err)
		}
		out[oid] = fn
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("output functions: %w", err)
	}
	for i := range cols {
		cols[i].Output = out[cols[i].OID]
	}
	return cols, nil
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
