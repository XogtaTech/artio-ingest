> **Superseded.** The repository README as it stood until 12 December 2026, kept
> for its history. Some statements in it were already stale then (the
> gomainframe and iceberg-go versions, the CI module counts); the current
> README and `third_party/iceberg-go/PATCHES.md` are right.

# xogtatech data platform

All-Go, no-JVM lakehouse ingestion: extract anywhere, transfer to any cloud,
and ingest to Iceberg. Artio Orchestra schedules single-run `artio-run` contracts and receives
transport-neutral governance evidence without requiring on-prem endpoints to
be exposed to the cloud.

## Tools

| Tool | Role | Status |
|---|---|---|
| gomainframe | Published Apache-2.0 Go module for copybooks, EBCDIC, mainframe numeric formats, framing, and DB2 LOAD cards | Consumed as `github.com/xogtatech/gomainframe` v1.0.3, pinned in artio-decode and artio-extract (strict packed-decimal sign validation: a digit in the sign position is a framing error, not a positive number). Upgrading from v1.0.2 makes decoding stricter: mis-framed records that used to decode into plausible values now fail |
| artio-decode | The mainframe-to-Parquet command (pure Go; `make dist-aix-ppc64` builds `cmd/artio-decode` for AIX), over [mainframeconv](https://github.com/xogtatech/mainframeconv) (Apache-2.0), which owns the decode loop, the Parquet writers and shard rolling. Its own library packages were folded into mainframeconv; artio-extract and artio-etl import mainframeconv directly | Built and conformance-tested |
| artio-extract | Extraction: `unload` (mainframe files), `sql` (PG/MySQL/MSSQL/Oracle/Sybase/SQLite pure-Go; DB2 `-tags db2sql`; any ODBC `-tags odbcsql`), `sql -bulk` (PG COPY binary), `files` (csv/jsonl/avro/parquet), `kafka` (bounded topic windows), `verify`, `resync` (delivers shards a run had to hold locally); parallel, watermark incremental, manifests; `-shard-bytes` on every extractor including `unload`; column DQ and tokenization in the stream; does not build for AIX (its pure-Go SQLite driver, `modernc.org/sqlite`, has no AIX port) | Code complete; tests included |
| artio-ship | Any-cloud transfer: azcopy / rclone / native SDK backends (native = the only backend on AIX; `make dist-aix-ppc64` in artio-ship builds `cmd/artio-ship` for aix/ppc64) | Code complete incl. native backend; platform-ci also cross-compiles it for every release target |
| artio-load | Iceberg read/write: `append` (zero-rewrite AddFiles), `snapshot` (replace one partition), atomic `upsert` (copy-on-write), `catalog` (browse namespaces, tables, columns); catalogs `rest`, `polaris`, `unity`, `glue`, `biglake`, `sql`, `hive`; `-create-if-absent` and gated schema evolution; replay guard (input-manifest SHA), commit-conflict retry, orphan cleanup; an append-only Delta adapter behind `-tags delta`; merge-on-read declined loudly (docs/repro-iceberg-mor) | Code complete; iceberg-go v0.6.0 seams isolated in internal/ice/ice.go |
| artio-run | Single-run contracts: `scaffold`, `validate`, `scan-secrets`, `run`, `status`, `archive`; capability-gated validation, drift and history DQ pre-commit, Artio Orchestra governance bundles, OpenLineage run events, metrics and a trace per run | Code complete; `validate` refuses features the toolchain cannot honour |
| artio-tokstage | In-stream protection: FF1 format-preserving encryption (NIST-vector tested), the artio-custody batch client, `encrypt` under a per-subject key from Artio Keyring, and the text operators `pseudonymize` (keyed HMAC) and `mask`; optional Luhn check-digit preservation on fpe columns | Code complete |
| artio-dq | Column-level data-quality checks over record batches and Parquet, evaluated before any commit | Shared by extract (in the stream) and load (pre-commit) |
| artio-obs | Request ids, Prometheus metrics, W3C/OTLP tracing, JSON logging and live/ready, stdlib only, copied into custody's and keyring's cores | Code complete; tests included |
| artio-secrets | Credential references (`env:`, `file:`, `vault:`, `awssm:`, `azkv:`) with current and previous versions for rotation, and the scanner that keeps values out of contracts | Code complete; tests included; CI-gated |
| artio-ingest-api / artio-ingest-ui | Contract authoring control plane (dev-phase; meant to bind loopback, path-confined, capability-aware); sessions via LDAP bind and OIDC authorization-code flow; publishes contracts to GitHub or Bitbucket | Code complete |
| artio-custody | The licensed vault that mints irreversible surrogate tokens | **Not in this repository.** Separate repo, the same licence terms; the packaging boundary runs exactly there (docs/packaging.md). Its client half ships here as `artio-tokstage/tokclient` |
| keyring | Per-subject data encryption keys and their destruction (crypto-shredding), for the `encrypt` mode | **Not in this repository.** artio-extract requires `github.com/xogtatech/artio-keyring/client` by version; no checkout of it is needed |

The DB2 and ODBC source types need a native driver installed on the host that
runs the extract; it is the operator's prerequisite and is deliberately not
bundled. See [docs/native-drivers.md](docs/native-drivers.md).

See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for what can run with what,
and `.github/workflows/` for what gates every push (all nine Go modules,
gofmt, vet, govulncheck, race-detected tests, plus artio-ingest-api's pytest suite,
artio-ingest-ui's build and the contract secret scan; nightly: the parity suite,
the whole toolchain uncached, fuzz bursts).

## The custody boundary

`vault-token` mode calls artio-custody, which is not in this tree and is not
required to build or test anything here. What is here is `tokclient`, and it
ships here deliberately: putting the client in a separately licensed product
would mean the binaries everyone builds from this repository could not be the
same binaries.

The client fails closed by rule: vault unreachable, batch timeout, or
partial-batch ambiguity aborts the run. A tokenization client that degrades
gracefully is a client that writes card numbers to a lakehouse. Artio Custody must be
at least as new as the tokclient talking to it: the client assumes idempotent
assignment under retry, which early vault prototypes did not guarantee.

## Build order (dev machine)

    cd artio-decode   && go build ./cmd/artio-decode && go test ./...
    cd artio-extract  && go build ./cmd/artio-extract && go test ./...
                    # variants: -tags db2sql (IBM clidriver), -tags odbcsql (unixODBC)
                    # both need a C library this project does not ship:
                    # see docs/native-drivers.md
    cd artio-ship     && go build ./cmd/artio-ship
    cd artio-load     && go build ./cmd/artio-load      # -tags delta for the Delta adapter
    cd artio-run      && go build ./cmd/artio-run && go test ./...

Every module's path is where it lives (`github.com/xogtatech/artio-ingest/<dir>`)
and no `go.mod` has a `replace` directive, so each builds from this checkout
alone and installs from its path:

    go install github.com/xogtatech/artio-ingest/artio-extract/cmd/artio-extract@<commit>

The libraries (artio-dq, artio-tokstage, artio-obs,
artio-secrets, artio-catalog, and the iceberg-go fork in third_party) are
required by the commands at pseudo-versions of pushed commits, so a command
builds against the library as of its pin, not as of the working tree. To
change a library and a command together, work in a local `go.work`
(`go work init ./artio-dq ./artio-extract`, ignored by git); to ship it,
push the library, then `go get github.com/xogtatech/artio-ingest/artio-dq@<commit>`
in the command's module. `ci/check.sh` says which pins are behind the tree.
artio-ingest-api locates the built binaries on PATH or in `~/.artio/bin`.

## Seams

The iceberg-go calls in artio-load/internal/ice/ice.go are each marked
`// SEAM:` with the alternative shape they were written against, because
that API moved between releases; the pin is v0.6.0. The other places a
dependency's surface is load-bearing: `compute.FilterTable` in
artio-load/internal/ingest, azblob `UploadFileOptions` and aws-sdk-go-v2
`BaseEndpoint` / `UsePathStyle` in artio-ship's native backend, and the
driver-name strings in artio-extract/cmd/artio-extract/drivers.go.

## Tests

```bash
ci/check.sh          # this repository: every module, gofmt + vet + build + race
ci/check-estate.sh   # every repository beside it, each with its own gate
```

The workflow in `.github/workflows/ci.yml` runs the same checks on GitHub on
every push, for the ten library modules in its matrix. `ci/check.sh` finds
modules rather than listing them, so it covers all fifteen: those ten and the
five deploy/ tools (the platform demo and four blogstack benchmarks). Each gate
prints what it does not cover.

- Go: `go test ./...` in every module; healthcare fixtures and golden
  fingerprints pin cross-implementation parity.
- tests/xogtatech_flow_tests.py: the 27-test framework-flow suite, run nightly.
- tests/liverun_driver.py: LIVE end-to-end execution: populate a real
  DB, scaffold, run all flows (parallel extract with exact coverage,
  watermark incremental to the row, CoW upsert with row-exact verify,
  SCD2 version math over an upsert carrying a history block, not a
  scd2 load mode, which does not exist; DQ pre-commit abort, drift
  failure on live DDL, digest-chain sweep). Container-run artifacts:
  tests/liverun-artifacts/.

## Harnesses and evidence (`deploy/`)

Not deployment manifests: the rigs that produce the evidence the docs cite.

| Path | What it is |
|---|---|
| `deploy/platform-demo/` | The demonstration estate, below |
| `deploy/scale/` | The scale matrix over 13 source types (csv, jsonl, parquet, avro, ebcdic, fixed-width, postgres, mysql, mariadb, sqlite, sqlserver, oracle, db2), driven by `run_matrix.py` / `run_direct.py`, with cost and lineage checks. Results in `artifacts/SCALE-REPORT.md` and per-run lineage JSON |
| `deploy/blogstack/` | Protected ingestion at ten million rows against a real Artio Custody and Artio Keyring, cold and warm; `RESULTS.md`, and `CRYPTOBENCH.md` for the vault in both directions |
| `deploy/testbed/` | Classification corpus and EBCDIC generators, incl. wide-card fixtures. Findings in `CLASSIFICATION-FINDINGS.md` |
| `deploy/uie2e/` | Browser-to-Iceberg end-to-end: docker-compose plus `ui_e2e.py`, walking sign-in through a run that creates the table |
| `deploy/marquez/` | OpenLineage collector stack for reading emitted bundles back, with `replay.sh` |
| `deploy/vault/` | A local HashiCorp Vault with an AppRole and a rotated secret; `verify.sh` runs a `vault:` contract end to end through the real extract, falling back across the rotation |
| `deploy/observability/` | Prometheus, Pushgateway, OTel collector, Tempo and Grafana with the provisioned `Artio Ingest platform` dashboard (runs, SLA, data quality, tokenization volume, services); `smoke.sh` proves a push and a span land |
| `deploy/migrations/` | One-off data migrations for the authoring store (catalog/connection splits, duplicate merges) |

Articles and their generated assets live in `docs/articles/` and
`docs/article-assets/`; the measurement records in `docs/measurements/`.

## The demo

`deploy/platform-demo/` runs one retail-banking estate end to end on one
machine: a 10M-row KYC profile in Oracle, a 10M-record EBCDIC card feed
described by a copybook, and a branch lookup in Postgres. The three
contracts were authored in the Artio Ingest UI with a screenshot at every step,
protected five ways (`encrypt` under each customer's own Artio Keyring key,
`fpe`, `pseudonymize`, `mask`, and `vault-token` through Artio Custody), ingested
by `artio-run` into Iceberg, aggregated by artio-etl, and every run started
from Artio Orchestra's console: watermark deltas, `mode=full` reloads, file-watch
arrivals, control files with counts and digests, a business date carried
into the table and the lineage. `README.md` there holds the measured numbers
and the findings; `GUIDE.md` the day-by-day walk; `RUNBOOK.md` and
`estate.sh` bring the machine to a phase within its memory; `PLAN-cloud.md`
and `cloud/` the same estate on AWS, Google Cloud and Azure. Evidence (screenshots, run
manifests, governance bundles) is under `evidence/`.

## Pending build work (designed, not yet coded)

artio-load: `append -local`; artio-ship: `-input-manifest` chain link;
`-json` output modes; `artio-run run -step`; `artio-run provision`;
sample-based engine validation (`validate -source`); the standalone
one-time backfill tool; artio-decode roadmap items (IXF, FastExport/TPT;
see artio-decode/ROADMAP.md). Delta ingest is append-only and separately
built; see docs/COMPATIBILITY.md.

## Observability

`artio-run` logs JSON with the pipeline and run id on every line, opens one
trace per run with a span per step (continued into artio-extract's keyring
and custody calls through `TRACEPARENT`), and publishes the run's metrics
twice: to `<run dir>/metrics.prom` always, and to a Pushgateway with
`-metrics-push` or `ARTIO_PUSHGATEWAY`. They are gauges describing the
last run of each pipeline (outcome, duration, per-step time and exit
code, rows extracted, values protected, DQ verdicts), which is what the
SLA and data-quality rows of the dashboard read. artio-ingest-api carries a
request id on every response, logs JSON, and serves `/v1/live`,
`/v1/ready` and `/metrics`. See `deploy/observability/README.md`.

## Secrets

A contract, a connection and a remote hold references, never values.
`dsn_ref`, `auth_ref`, `props_ref` (and artio-ingest-api's `dsn_ref`, `props_ref`
and `token_ref`) accept `env:NAME`, `file:/path`,
`vault:<mount>/data/<path>#<key>`, `awssm:<name>#<key>` and
`azkv:<vault>/<secret>`; artio-run resolves them at run time against
whatever backends the environment configures and hands artio-extract both
the current credential and the version before the last rotation, so a
password rotated mid-run still opens. `artio-run validate` and the
`no secrets in contracts` CI job refuse a contract that carries a value.
See `artio-secrets/README.md`.

## Licence

**Business Source License 1.1**, converting to Apache-2.0 four years after each version's first public release. You may
read, modify and run it anywhere for development, testing and evaluation.
Production use is free for an organization that, with its affiliates, has
fewer than 50 employees and less than US$50 million in annual revenue; any
other production deployment needs a commercial licence from Xogta Technologies
Limited, and no one may offer it as a hosted service under the grant. See
[LICENSE](LICENSE).
