# xogtatech data platform

All-Go, no-JVM lakehouse ingestion: extract anywhere, transfer to any cloud,
and ingest to Iceberg. Raaga schedules single-run `snook-run` contracts and receives
transport-neutral governance evidence without requiring on-prem endpoints to
be exposed to the cloud.

## Tools

| Tool | Role | Status |
|---|---|---|
| gomainframe | Published Apache-2.0 Go module for copybooks, EBCDIC, mainframe numeric formats, framing, and DB2 LOAD cards | Consumed as `github.com/xogtatech/gomainframe` v1.0.3, pinned in snook-decode and snook-extract (strict packed-decimal sign validation: a digit in the sign position is a framing error, not a positive number). Upgrading from v1.0.2 makes decoding stricter — mis-framed records that used to decode into plausible values now fail |
| snook-decode | gomainframe records → Arrow/Parquet (pure Go, AIX); owns the decode loop, its Parquet writer, and shard rolling | Built and conformance-tested |
| snook-extract | Extraction: `unload` (mainframe files), `sql` (PG/MySQL/MSSQL/Oracle/Sybase pure-Go; DB2 `-tags db2sql`; any ODBC `-tags odbcsql`), `kafka` (bounded topic windows), `sql -bulk` (PG COPY binary), `verify` — parallel, watermark incremental, manifests; `-shard-bytes` on every extractor including `unload` | Code complete; tests included |
| snook-ship | Any-cloud transfer: azcopy / rclone / native SDK backends (native = the only backend on AIX; `make dist-aix-ppc64`) | Code complete incl. native backend |
| snook-load | Iceberg read/write: `append` (zero-rewrite AddFiles), atomic `upsert` (copy-on-write); `-create-if-absent` and gated schema evolution; replay guard (input-manifest SHA), commit-conflict retry, orphan cleanup; v0.6.0 RowDelta APIs available for a future merge-on-read strategy | Code complete; iceberg-go seams isolated in internal/ice/ice.go |
| snook-run | Single-run contracts with capability-gated validation, drift/DQ pre-commit, Raaga governance bundles, OpenLineage run events | Code complete; `validate` subcommand refuses features the toolchain cannot honour |
| snook-tokstage | In-stream protection: FF1 format-preserving encryption (FIPS-vector tested), vault-token client, and the text operators `pseudonymize` (keyed HMAC) and `mask`; optional Luhn check-digit preservation on fpe columns | Code complete |
| snook-dq | Column-level data-quality checks over Parquet, evaluated before any commit | Shared by extract and load |
| snook-obs | Request ids, Prometheus metrics, W3C/OTLP tracing, JSON logging and live/ready — stdlib only, copied into custody's and keyring's cores | Code complete; tests included |
| snook-secrets | Credential references (`env:`, `file:`, `vault:`, `awssm:`, `azkv:`) with current and previous versions for rotation, and the scanner that keeps values out of contracts | Code complete; tests included; CI-gated |
| snook-api / snook-ui | Contract authoring control plane (dev-phase; loopback-bound, path-confined, capability-aware); sessions via LDAP bind and OIDC authorization-code flow | Code complete |
| snook-custody | The licensed vault that mints irreversible surrogate tokens | **Not in this repository.** Separate repo, separate licence — the open-core boundary runs exactly there (docs/packaging.md). Its client half ships here as `snook-tokstage/tokclient` |

The DB2 and ODBC source types need a native driver installed on the host that
runs the extract; it is the operator's prerequisite and is deliberately not
bundled — see [docs/native-drivers.md](docs/native-drivers.md).

See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for what can run with what,
and `.github/workflows/` for what gates every push (all seven Go modules,
race-detected, plus snook-api and snook-ui; nightly parity suite, fuzz bursts,
govulncheck).

## The custody boundary

`vault-token` mode calls snook-custody, which is not in this tree and is not
required to build or test anything here. What is here is `tokclient`, and it
ships in the OSS core deliberately: putting the client behind the licence would
mean the free binaries could not be the same binaries.

The client fails closed by rule — vault unreachable, batch timeout, or
partial-batch ambiguity aborts the run. A tokenization client that degrades
gracefully is a client that writes card numbers to a lakehouse. Custody must be
at least as new as the tokclient talking to it: the client assumes idempotent
assignment under retry, which early vault prototypes did not guarantee.

## Build order (dev machine; the build container had no Go toolchain)

    cd snook-extract  && go mod tidy && go build ./cmd/snook-extract && go test ./...
                    # variants: -tags db2sql (IBM clidriver), -tags odbcsql (unixODBC)
                    # both need a C library this project does not ship:
                    # see docs/native-drivers.md
    cd snook-ship && go mod tidy && go build ./cmd/snook-ship
    cd snook-load  && go mod tidy && go build ./cmd/snook-load   # seam list below
    cd snook-run      && go mod tidy && go build ./cmd/snook-run && go test ./...

snook-extract's go.mod `replace` points at ../snook-decode, ../snook-dq and
../snook-tokstage; snook-load's points at ../snook-dq (siblings in this layout).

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
  SCD2 version math over an upsert carrying a history block — not a
  scd2 load mode, which does not exist — DQ pre-commit abort, drift
  failure on live DDL, digest-chain sweep). Container-run artifacts:
  tests/liverun-artifacts/.

## Harnesses and evidence (`deploy/`)

Not deployment manifests — the rigs that produce the evidence the docs cite.

| Path | What it is |
|---|---|
| `deploy/scale/` | The scale matrix over 13 source types (csv, jsonl, parquet, avro, ebcdic, fixed-width, postgres, mysql, mariadb, sqlite, sqlserver, oracle, db2), driven by `run_matrix.py` / `run_direct.py`, with cost and lineage checks. Results in `artifacts/SCALE-REPORT.md` and per-run lineage JSON |
| `deploy/testbed/` | Classification corpus and EBCDIC generators, incl. wide-card fixtures and `shard-bootstrap`. Findings in `CLASSIFICATION-FINDINGS.md` |
| `deploy/uie2e/` | Browser-to-Iceberg end-to-end: docker-compose plus `ui_e2e.py`, walking sign-in through a run that creates the table |
| `deploy/marquez/` | OpenLineage collector stack for reading emitted bundles back, with `replay.sh` |
| `deploy/vault/` | A local HashiCorp Vault with an AppRole and a rotated secret; `verify.sh` runs a `vault:` contract end to end through the real extract, falling back across the rotation |
| `deploy/observability/` | Prometheus, Pushgateway, OTel collector, Tempo and Grafana with the provisioned `Snook platform` dashboard (runs, SLA, data quality, tokenization volume, services); `smoke.sh` proves a push and a span land |
| `deploy/migrations/` | One-off data migrations for the authoring store (catalog/connection splits, duplicate merges) |

Articles and their generated assets live in `docs/articles/` and
`docs/article-assets/`.

## Pending build work (designed, not yet coded)

snook-load: `append -local`; snook-ship: `-input-manifest` chain link;
`-json` output modes; `snook-run run -step`; `snook-run provision`;
sample-based engine validation (`validate -source`); the standalone
one-time backfill tool; snook-decode
roadmap items (IXF, FastExport/TPT, DB2-path sharding). Delta support waits on
delta-go maturity; see docs/COMPATIBILITY.md.

## Observability

`snook-run` logs JSON with the pipeline and run id on every line, opens one
trace per run with a span per step (continued into snook-extract's keyring
and custody calls through `TRACEPARENT`), and publishes the run's metrics
twice: to `<run dir>/metrics.prom` always, and to a Pushgateway with
`-metrics-push` or `SNOOK_PUSHGATEWAY`. They are gauges describing the
last run of each pipeline — outcome, duration, per-step time and exit
code, rows extracted, values protected, DQ verdicts — which is what the
SLA and data-quality rows of the dashboard read. snook-api carries a
request id on every response, logs JSON, and serves `/v1/live`,
`/v1/ready` and `/metrics`. See `deploy/observability/README.md`.

## Secrets

A contract, a connection and a remote hold references, never values.
`dsn_ref`, `auth_ref`, `props_ref` (and snook-api's `dsn_ref` and
`token_ref`) accept `env:NAME`, `file:/path`,
`vault:<mount>/data/<path>#<key>`, `awssm:<name>#<key>` and
`azkv:<vault>/<secret>`; snook-run resolves them at run time against
whatever backends the environment configures and hands snook-extract both
the current credential and the version before the last rotation, so a
password rotated mid-run still opens. `snook-run validate` and the
`no secrets in contracts` CI job refuse a contract that carries a value.
See `snook-secrets/README.md`.
