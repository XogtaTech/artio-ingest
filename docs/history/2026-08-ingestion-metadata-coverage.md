# The generic ingestion metadata, checked against the platform

> **Record, August 2026.** One checklist against the authoring UI as it was that
> month. Some of the gaps have closed since (a CSV source's delimiter and
> header, and `direct-ingest` for file sources, among them). The current fields
> are in [artio-run's README](../../artio-run/README.md) and
> [docs/CONFIG-FILES.md](../CONFIG-FILES.md).

Every field in `journey/ingestion.txt` entered through the UI on a new pipeline,
saved, and executed with `artio-run`. No API shortcuts and no harness: the UI
authors a contract and stops, so `artio-run run <contract.yaml>` is the product's
execution path.

Two pipelines were built and run:

| pipeline | shape | result |
|---|---|---|
| `patients_ingestion_v1` | postgres → `direct-ingest` → iceberg, append | 2003 rows, 3 snapshots |
| `claims_file_ingestion_v1` | parquet → `ingest-only` → iceberg, append | 500 rows, 1 snapshot |

Both read back with pyiceberg rather than trusting the writer. Both published
their classification to the catalog as `artio.classification.*` properties.

Of the 21 fields the document lists: **10 can be entered in the UI, 5 are partial
or API-only, and 6 have no home at all.**

## 1. Common metadata

| field | status | where it lives, or why not |
|---|---|---|
| `pipeline_id` | yes | contract name |
| `source_type` | yes | derived from the Source type; no FILE/RDBMS switch, and none needed |
| `target_catalog` | yes | catalog select |
| `target_schema` | partial | the Namespace box is local component state and is **never written to the draft** — it only filters the table list, and the namespace must be repeated inside `target_table` |
| `target_table` | yes | `dest_table`, required to be `namespace.table` |
| `write_mode` | partial | append and upsert work; **OVERWRITE does not exist**; `scd2` is no longer offered anywhere — the UI, the API and contract validation all refuse it, because artio-load has no scd2 mode. History on an upsert is a separate shape that does render, as the `load.scd2` block |
| `primary_keys` | yes | `load_keys`, shown only for upsert |
| `partition_cols` | **absent** | nothing writes an Iceberg partition spec. `partition_column` is a different thing: the column a parallel *read* is split on |
| `enable_uniform` | n/a | Delta UniForm; `dest_format` picks iceberg or delta directly |

## 2. File-based

| field | status | where it lives, or why not |
|---|---|---|
| `source_path` | yes | File box |
| `file_format` | yes | csv, jsonl, parquet, avro, copybook, fixed — `jsonl`, not general `json` |
| `format_options` | **absent** | no delimiter/header/inferSchema; the CSV reader always assumes a header and types every column as string |
| `schema_location` | n/a | the schema is in the contract and fingerprinted; drift fails the run rather than evolving |
| `checkpoint_location` | n/a | nothing streams; incremental position is a watermark in the run state directory |

## 3. Database-based

| field | status | where it lives, or why not |
|---|---|---|
| `secret_scope` | partial | no scope concept; credentials are named not stored — `env:`, `file:` or `vault:` |
| `db_url_key` | yes | "DSN env var" → `dsn_ref: env:NAME` |
| `source_table` | yes | dropdown from a live query |
| `load_type` | **not authored** | FULL vs INCREMENTAL is a run-time flag (`-incremental`), not contract state. The pipeline definition cannot say it is incremental, so two schedulers can disagree about one contract |
| `watermark_column` | yes | select |
| `partition_column` | API only | in the draft and the contract's `extract` block, honoured by the engine, **no control in the UI** |
| `num_partitions` | API only | same, as `parallel` |

## Append-only does not work for files

The document states primary ingestion is append only. For databases that is
right, and `direct-ingest` is built for it. For files it cannot currently run:

- `append` commits files already landed at `landed_prefix`;
- `extract-ingest` converts a CSV but never lands it there, so append is refused;
- `direct-ingest` does land files but is refused for every file source;
- `extract-transfer-ingest` is the only combination that validates, and needs
  rclone or azcopy and a real object store;
- `s3compat` is offered as a transfer provider but is unreachable either way —
  artio-ship takes `--endpoint` and the transfer block has no field for one.

Parquet plus `ingest-only` is the only append path that runs, and it needs the
file to arrive already converted *and* carrying a sidecar manifest, which nothing
in the UI produces.

The cheapest fix is to let `direct-ingest` accept a convertible file source and
write the converted Parquet to `landed_prefix` — the same thing it already does
for a database.

## Present in the engine, unreachable from the UI

- `extract.split_strategy` — validated by the Go contract and passed to
  artio-extract by the runner, but the API's `render()` has no line for it, so no
  contract can carry one.
- `partition_column`, `parallel`, `source_query`, `policy_schema_check`,
  `policy_on_drift`, `transfer_dest_path`, `luhn_scan`, `vault` — in the draft
  model, absent from the screen.
- The scd2 sub-block, contract labels and lineage refs exist only in Go.

In the other direction, the platform carries a good deal the document does not
ask for: per-column PII/PCI classification with protection modes, data quality
rules, schema fingerprinting with a drift policy, aliases and skips, computed
columns, and a named reviewer on the classification.

## Faults found while doing this

Found by building and running, not by reading. All fixed, with tests.

- **Every CLI flag after the contract path was silently ignored** (`e654d7c`).
  Go's flag parser stops at the first positional, and artio-run's own usage line
  documents that order — so the documented invocation ran a full extract while
  reporting success. `deploy/scale/run_matrix.py` was affected too.
- **Six of the eight DQ checks were evaluated by nothing** (`cad53ec`, `f5cca5f`).
  Authored, validated, rendered, discarded. Now evaluated in a shared module by
  whichever binary sees the rows first, so externally produced files are checked.
- **An empty incremental run failed the pipeline** (`e654d7c`). Iceberg refuses a
  zero-row Parquet file and refuses the batch with it. Empty batches are skipped;
  `row_count_min` now makes "nothing arrived" a loud assertion instead.
- **Generating a contract rewrote the saved draft** (`26d1b21`). A read mutated
  stored state, and corrected convertible files to a flow the engine refuses.
