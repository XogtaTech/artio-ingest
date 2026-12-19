# artio-run

Contract-driven orchestration for the xogtatech data tools. A contract is
the per-JOB definition of one table's pipeline: source, schema, load
semantics, DQ rules, protection; a manifest is the per-RUN record of what
actually happened. artio-run turns contracts into tool invocations and
compares run evidence against the contract's declarations.

    artio-run scaffold -from-manifest extract.manifest.json -name customer
    artio-run validate contracts/customer.yaml
    artio-run scan-secrets contracts/
    artio-run run contracts/customer.yaml -incremental
    artio-run status
    artio-run archive contracts/customer.yaml -to /landing/archive

artio-run adds no data-plane code: artio-extract extracts, artio-ship transfers,
artio-load ingests. artio-run execs the binaries (PATH or `-bin-dir`), chains
their manifests, keeps filesystem state (`state/<contract>/runs/<ts>` with a
`latest` symlink, or a pointer file where symlinks are unavailable), performs
drift detection (run fingerprint vs contract schema, or name-set comparison
with `policy.schema_check: names`), evaluates the history-scoped DQ rules
(`row_count_min`, `row_count_delta_pct_max`; column rules are evaluated by
artio-extract and reported in its manifest), and emits `run.json` as the
chain-of-custody root. Every run directory also holds `openlineage.json`,
`metrics.prom`, and each step's manifest.

`validate` refuses a contract that holds a credential value, names a column
the schema does not define, or asks for something the toolchain cannot do:
`destination.format: delta` needs `-allow-delta` (validate and run), and
`load.mode: scd2` is refused outright because artio-load has no such mode.
It then checks the contract against its destination's egress policy (below)
and prints the policy and who stated it; a contract its destination does not
admit is `refused:`, exit 1.
`scan-secrets` runs the same credential scan over files or directories and
exits 1 on a finding, so it can gate a commit.

Flows (inferred; `run.flow` overrides). With no transfer block the default
is `direct-ingest`: the extract writes Parquet at `destination.landed_prefix`
and the loader commits it by reference, no local staging. With a transfer
block: `extract-transfer-ingest`. A `files` source that is already Parquet
infers `transfer-ingest` (with transfer) or `ingest-only` (without); a `files`
source with `source.format` csv, jsonl or avro is converted, so it infers
`extract-transfer-ingest` or `direct-ingest`. `extract-ingest` stages through
the run directory and must be named explicitly. Legacy values `direct` and
`ingest` are accepted and mean `extract-ingest` and `ingest-only`.

## Run flags

`run` takes `-incremental` (watermark continuation from the latest run),
`-state`, `-bin-dir`, `-env` (or `ARTIO_ENV`: which entry of the contract's
`paths` block to apply), `-source-file` (the file a file source reads on this
run), `-marker` (or `ARTIO_ORCHESTRA_MARKER_FILE`: the JSON control file that released
the run; its `data_file` becomes the source and its records, bytes and digests
are reconciled and recorded under `reconciliation` in `run.json`),
`-business-date`, `-artio-orchestra-context`, `-evidence-out`, `-events-out` (evidence
events streamed one JSON object per line as they happen), `-openlineage-url`
(or `OPENLINEAGE_URL`), `-metrics-push` (or `ARTIO_PUSHGATEWAY`),
`-egress` (or `ARTIO_EGRESS`: the destination's egress policy for this run,
`protected` or `permitted`; `validate` takes it too) and `-allow-delta`.

The business date is the day the data is for, `YYYY-MM-DD`, from
`-business-date`, else `ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE` or
`ARTIO_ORCHESTRA_PARAM_EFFECTIVE_DATE`, and a control file's `business_date` wins over
both; with none of them it is the run's own date. It resolves
`${run.business_date}` in added-column values, source queries and a snapshot
partition value, is recorded on `run.json` with its source, is a field of the
evidence bundle, and becomes the OpenLineage nominal-time window of the run.

Logs are JSON on stderr with the pipeline and run id on every line. One trace
is opened per run with a span per step, continued from a caller's
`TRACEPARENT` and exported when `OTEL_EXPORTER_OTLP_ENDPOINT` is set. The
run's gauges are always written to `<run dir>/metrics.prom` and pushed to a
Pushgateway when one is configured.

## Table destinations

Table format and catalog provider are independent contract fields:

```yaml
destination:
    format: iceberg                 # iceberg | delta (delta needs -allow-delta)
    catalog:
        provider: polaris             # rest | polaris | unity | glue | biglake | sql | hive | path
        uri: https://polaris.example/api/catalog
        props_ref: env:CATALOG_PROPS
    table: raw.customer               # namespace.table
    load:
        mode: append                  # append | upsert | snapshot
    landed_prefix: s3://warehouse/raw/customer/data
    create_if_absent: true            # create the table from schema.fields
    schema_evolution: add             # none | add | force
    mirrors: [gs://mirror/raw/customer/data]
    catalogs_also:
        - name: gcp
          catalog: {provider: biglake, uri: ..., props_ref: env:BIGLAKE_PROPS}
          mirror: gs://mirror/raw/customer/data
```

Omitting `format` preserves the Iceberg default. The former `catalog.type`
field remains a compatibility alias for `catalog.provider`. Iceberg supports
`append`, atomic copy-on-write `upsert` (`load.keys` required) and `snapshot`
(`load.partition_by`, usually an added `business_date` column, so a full daily
snapshot replaces its own partition). The current `iceberg-go` dependency
also supports row-delta merge-on-read operations for format-v2+ tables; that
is a separate future execution strategy. Delta ingest is append-only, on the
`path` and `unity` providers, and is refused unless the loader was built with
delta enabled and the run passes `-allow-delta`; SCD and general merge
semantics belong in the transform layer.

`mirrors` are further locations every shard is written to in the same pass
as the primary; any mirror failing fails the run. `catalogs_also` commits the
same load into further catalogs, each over one of those mirrors, as one more
`ingest:<name>` step with its own manifest; the first to fail fails the run.
A `paths` block keyed by environment overrides `data`, `copybook`,
`loadcard`, `path`, `dest_path`, `landed_prefix` and `mirrors` for the
environment named by `-env`. Other contract blocks: `schema.fields` with
per-column `target`, `skip`, `physical_type` and `iceberg_type`;
`schema.added` for constant destination columns; `extract` budgets
(`parallel`, `partition_column`, `watermark_column`, `split_strategy`,
`shard_bytes`, `tokenize_workers`, `vault_concurrency`, `decode_workers`,
`batch_rows`, `vault_window`); `tokenization` (classified columns, modes,
acknowledged downgrades); `dq.rules`; `source.archive_to` and a landing
pattern in `source.path` (one file per run, oldest first, moved with
`artio-run archive`).

`dsn_ref`, `props_ref`, `auth_ref` and `brokers_ref` are `env:`, `file:`,
`vault:`, `awssm:` or `azkv:` references in the contract, resolved through artio-secrets at run
time with the previous version alongside the current one for rotation.
`env:NAME` is read from the owner-only file `NAME_FILE` names; the plain
variable `NAME` is refused unless `artio-run run` is given
`-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1` is set (see
`artio-secrets/README.md`).
A Kafka source names its brokers plainly (`brokers:`) or, where the address
differs from machine to machine, by reference (`brokers_ref:`), never both.
Resolved properties are passed to `artio-load` through its environment, not
argv. `auth_ref` reaches artio-ship as `--vault-secret-path` when it is a
`vault:` reference to a whole secret, which artio-ship reads with its own
Vault client; any other reference is resolved here and handed over as
`CLOUDCOPY_AUTH_FILE`. It must resolve to the provider's credential set as a
JSON object (the fields of artio-ship's Vault secret), or for `azure` to a
bare SAS token; anything else fails the run before the extract (see
"Credentials from a contract" in `artio-ship/README.md`).

## Destination egress policy

Classification and protection are separate decisions. A contract may
classify a column and carry it in the clear (`mode: none`; for a pci column
only with `descoping: none`, `unprotected_reason`, `acknowledged_by` and
`acknowledged_at`), and such a contract is valid. Whether that column may
reach the destination is the destination's policy:

| Policy | What the destination admits |
|---|---|
| `protected` | Only protected values. Every classified column must be `vault-token`, `fpe`, `pseudonymize`, `mask` or `encrypt` (with `on_unavailable: fail`). A column declared `mode: none`, acknowledged or not, or `encrypt` with `on_unavailable: skip`, is refused. |
| `permitted` | Classified columns carried in the clear, as the contract declares them. For a lake on the same site as the source. |

The policy can be stated in three places, by whoever knows the answer, and
they do not cover the same ground. The contract and the run speak for the
whole run, every place it writes:

```yaml
destination:
    catalog: bank-lake
    table: raw.customer
    egress: protected               # protected | permitted
```

and `-egress protected|permitted` or `ARTIO_EGRESS`. A catalogs-file entry
speaks for that one lake, the environment's description of where its storage
is:

```json
{"bank-lake": {"kind": "rest", "warehouse": "s3://warehouse/", "egress": "permitted", "...": "..."}}
```

Each place a run writes is resolved on its own: the primary catalog with its
landed prefix, each `catalogs_also` (or catalogs-file `also`) catalog with
its mirror, each other mirror, a landed prefix an environment moved away from
the lake's own landing, and the transfer bucket of a `*-transfer-*` flow.
`protected` stated for a destination wins, then `permitted`, then the
default. A lake's `permitted` entry covers that lake only: a cloud mirror or
a further catalog committed beside it is resolved by its own entry, or by
the default. Every destination receives the same columns, so the run is held
to the strictest of them, and `protected` stated anywhere wins: a contract
cannot loosen a lake whose catalogs entry says `protected`, a run cannot
loosen a contract that asked for it, and an on-site lake's exception cannot
loosen the cloud written beside it.

With nothing stated, each destination decides. One that is a local
filesystem path (`file://` or a path with no scheme, for both its files and
the storage behind its catalog) is `permitted`. Anything else is
`protected`: an object store, a catalog that keeps its own storage (an
inline REST, Glue, BigLake or Unity catalog, a `catalogs_also` entry with
`mirror: @table`), a mirror in another cloud, a transfer bucket. An on-site
object store cannot be told from a cloud bucket by its URL, so it is
`protected` until its catalogs entry, the contract or the run says
`permitted`.

The check runs in `validate` and again as the first thing `run` does: before
a run directory is created, before the source is opened, and so before any
row is written to the landed prefix or a mirror or committed to any catalog.
The refusal names each column, its class and mode, the policy and where the
policy came from. It cannot carry a value, because none has been read:

    egress policy protected (from the default, as the storage behind catalog
    bank-lake is not a local path) refuses "customer_id" (pii, mode none): ...

`run.json` records the policy each run was held to under `egress`, beside
`protection.classified_unprotected`, and under `egress.destinations` each
place the run wrote, its policy and who stated it, so a run-wide
`permitted` shows which destinations it covered. `validate` lists them when
there is more than one. The policy sees what the contract
classifies; a sensitive column left out of `tokenization` entirely is not
classified, and is not something the policy can refuse.

## Artio Orchestra scheduling

Artio Orchestra owns schedules, retries, calendars, dependencies, backfills, identities,
and alerting. `artio-run` remains a single-run engine and does not interpret schedule
hints from contracts. A Artio Orchestra execution supplies non-secret run context:

```json
{
    "tenant_id": "xogta",
    "project_id": "finance",
    "dataset_id": "raw.customer",
    "correlation_id": "019-run-correlation",
    "causation_id": "019-dispatch-message",
    "trace_id": "trace-01",
    "environment_id": "onprem-prod",
    "identity_audit_handle": "sha256:identity-audit-record",
    "component_version": "artio-run/0.1.0",
    "definition_version": "git:abc123",
    "container_image_digest": "sha256:<64 hex>",
    "retention_class": "audit-7y",
    "classification": "INTERNAL"
}
```

`container_image_digest` is required and checked against `sha256:<64 hex>`;
`component_version` must be a URI path, because it becomes the OpenLineage
producer. `schedule_instance_id`, `attempt_id`, `attempt_number` and
`parent_attempt_id` are carried when present. `retention_class` and
`classification` default as shown. `runner_digest`, when present, is the
`sha256:<64 hex>` of the artio-run binary the job was registered for: the run
hashes its own executable and refuses, before any data moves, if they differ.
`artio-run version` prints the build that a registration records as
`component_version`.

```bash
artio-run run contracts/customer.yaml \
    -artio-orchestra-context dispatch/artio-orchestra-context.json \
    -evidence-out handoff/artio-orchestra-evidence.json
```

The evidence bundle (schema 1.1.0) contains the business date and API-ready
`ArtifactReference`, `DatasetVersion`, and `EvidenceEvent` payloads plus
OpenLineage 2.0.2 `RunEvent` payloads. Each run collects `START` and
`COMPLETE` or `FAIL` events with one UUID, the physical input and output
datasets with the contract schema facet, a `columnLineage` facet on the output
naming which input column each destination column came from and whether it was
masked, and run facets: `nominalTime` (the business day), `parent` when an
orchestrator run is known, `errorMessage` on `FAIL`, and `artioLineage`
binding the run to its contract fingerprint and column-lineage digest. Without
`-evidence-out` the bundle is written to the run directory as
`artio-orchestra-evidence.json`; `-evidence-out` requires `-artio-orchestra-context`. A
trusted-side Artio Orchestra handoff registers governance records and posts each
`openlineage_events` item to `/projects/{project_id}/governance/openlineage`.
Artio Orchestra stores the standard JSON and can forward it to another
OpenLineage-compatible backend. `artio-run` never needs a Artio Orchestra endpoint or
token.

The same OpenLineage events are written on every run, with or without Artio Orchestra
context, to `<run dir>/openlineage.json`, and POSTed to a collector such as
Marquez when `-openlineage-url` or `OPENLINEAGE_URL` is set. A collector that
cannot be reached is reported and does not fail the run.

Dataset identities are inferred from the source kind and destination catalog:
a SQL source becomes `urn:xogta:source:<engine>:<hash of dsn_ref>` with the
table or a query hash as name, a file or unload source its directory and file
name, and the destination the catalog URI and table. For secret-backed sources
or aliases that need a globally stable physical identity, set both values
explicitly:

```yaml
source:
    lineage: {namespace: "db2://prod.example/CORE", name: "APP.CUSTOMER"}
destination:
    lineage: {namespace: "https://catalog.example", name: "raw.customer"}
```

The namespace and name follow OpenLineage dataset naming: together they must
identify the same physical dataset across jobs. Lineage overrides contain no
credentials.

## Isolation boundary

- `extract-transfer-ingest` runs where source credentials are available and
    transfers only Parquet plus native manifests out of that zone.
- `direct-ingest` runs where the source and the destination prefix are both
    reachable and writes the files once, at the prefix.
- `transfer-ingest` starts from pre-existing files and manifests; it needs no
    source endpoint.
- `ingest-only` runs in the cloud zone and needs no on-prem endpoint.
- Source DSNs, cloud credentials, and catalog credentials remain environment,
    file, Vault, AWS Secrets Manager or Azure Key Vault references. They are
    never written into Artio Orchestra context.
- OpenLineage events travel inside the same transport-neutral evidence bundle;
    no on-prem process calls a cloud lineage service unless an
    `-openlineage-url` collector is configured for it.

For datasets governed under OCDS, register the dataset and its OCDS publication
profile in Artio Orchestra before running `artio-run`. The profile pins OCDS version, publisher,
license, extensions, field/codelist mapping artifacts, and publication modes.
`artio-run` preserves schema and run evidence; it does not claim that an arbitrary
Parquet extract is an OCDS-conformant release or record package.
