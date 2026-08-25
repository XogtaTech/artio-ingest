# xogtatech data platform

All-Go, no-JVM lakehouse ingestion: extract anywhere, transfer to any cloud,
and ingest to Iceberg. Raaga schedules single-run `snook-run` contracts and receives
transport-neutral governance evidence without requiring on-prem endpoints to
be exposed to the cloud.

## Tools

| Tool | Role | Status |
|---|---|---|
| gomainframe | Published Apache-2.0 Go module for copybooks, EBCDIC, mainframe numeric formats, framing, and DB2 LOAD cards | Consumed as `github.com/XogtaTech/gomainframe` v1.0.3+ (strict packed-decimal sign validation) |
| snook-decode | gomainframe records → Arrow/Parquet (pure Go, AIX) | Built and conformance-tested |
| snook-extract | Extraction: `unload` (mainframe files), `sql` (PG/MySQL/MSSQL/Oracle/Sybase pure-Go; DB2 `-tags db2sql`; any ODBC `-tags odbcsql`), `kafka` (bounded topic windows), `sql -bulk` (PG COPY binary), `verify` — parallel, watermark incremental, manifests | Code complete; tests included |
| snook-ship | Any-cloud transfer: azcopy / rclone / native SDK backends (native = the only backend on AIX; `make dist-aix-ppc64`) | Code complete incl. native backend |
| snook-load | Iceberg read/write: `append` (zero-rewrite AddFiles), atomic `upsert` (copy-on-write); replay guard (input-manifest SHA), commit-conflict retry, orphan cleanup; v0.6.0 RowDelta APIs available for a future merge-on-read strategy | Code complete; iceberg-go seams isolated in internal/ice/ice.go |
| snook-run | Single-run contracts with capability-gated validation, drift/DQ pre-commit, Raaga governance bundles, OpenLineage run events | Code complete; `validate` subcommand refuses features the toolchain cannot honour |
| snook-tokstage | In-stream protection: FF1 format-preserving encryption (FIPS-vector tested) and vault-token client; optional Luhn check-digit preservation on fpe columns | Code complete |
| snook-dq | Column-level data-quality checks over Parquet, evaluated before any commit | Shared by extract and load |
| snook-api / snook-ui | Contract authoring control plane (dev-phase; loopback-bound, path-confined, capability-aware) | Code complete |

See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for what can run with what,
and `.github/workflows/` for what gates every push (all modules, race-detected;
nightly parity suite, fuzz bursts, govulncheck).

## Build order (dev machine; the build container had no Go toolchain)

    cd snook-extract  && go mod tidy && go build ./cmd/snook-extract && go test ./...
                    # variants: -tags db2sql (IBM clidriver), -tags odbcsql
    cd snook-ship && go mod tidy && go build ./cmd/snook-ship
    cd snook-load  && go mod tidy && go build ./cmd/snook-load   # seam list below
    cd snook-run      && go mod tidy && go build ./cmd/snook-run && go test ./...

snook-extract's go.mod `replace` points at ../snook-decode (sibling in this layout).

## First-compile watchlist (the honest write-blind seam list)

1. snook-load internal/ice/ice.go — ALL iceberg-go calls, each marked
   `// SEAM:` with its likely alternative (catalog.Load shape,
   Scan().PlanFiles, FileIO accessors, txn.Commit). AddFiles /
   ReplaceDataFiles signatures came from the v0.6 commit stream.
2. snook-load internal/ingest — compute.FilterTable (arrow-go kernel).
3. snook-ship native backend — azblob UploadFileOptions field shapes,
   aws-sdk-go-v2 BaseEndpoint / UsePathStyle.
4. snook-extract — driver-name strings: pgx "pgx", go-ora "oracle",
   thda/tds "tds"; pgx CopyTo plumbing in cmd/snook-extract/sql_bulk.go.
5. All go.mod version pins are tidy-corrected; go.sum regenerates.

## Tests

- Go: `go test ./...` in snook-extract, snook-load, snook-run — healthcare fixtures,
  golden fingerprints pinning cross-implementation parity.
- tests/xogtatech_flow_tests.py — 27-test framework-flow suite
  (executed in the build container: 27/27).
- tests/liverun_driver.py — LIVE end-to-end execution: populate a real
  DB, scaffold, run all flows (parallel extract with exact coverage,
  watermark incremental to the row, CoW upsert with row-exact verify,
  SCD2 with reconciling version math, DQ pre-commit abort, drift
  failure on live DDL, digest-chain sweep). Container-run artifacts:
  tests/liverun-artifacts/.

## Pending build work (designed, not yet coded)

snook-load: scd2 mode (the contract layer validates it; the runner refuses it
loudly until the loader implements it); `append -local`; snook-ship:
`-input-manifest` chain link; `-json` output modes; `snook-run run -step`;
`snook-run provision`; sample-based engine validation (`validate -source`);
the standalone one-time backfill tool; snook-decode roadmap items (IXF,
FastExport/TPT, DB2-path sharding). Delta support waits on delta-go maturity;
see docs/COMPATIBILITY.md.
