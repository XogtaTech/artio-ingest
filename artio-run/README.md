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
    artio-run evidence retry state/customer/runs/<ts> -contract contracts/customer.yaml

artio-run adds no data-plane code: artio-extract extracts, artio-ship transfers,
artio-load ingests. artio-run execs the binaries (PATH or `-bin-dir`), chains
their manifests, keeps filesystem state (`state/<contract>/runs/<ts>` with a
`latest` symlink, or a pointer file where symlinks are unavailable), performs
drift detection (run fingerprint vs contract schema, or name-set comparison
with `policy.schema_check: names`), evaluates the history-scoped DQ rules
(`row_count_min`, `row_count_delta_pct_max`; column rules are evaluated by
artio-extract and reported in its manifest, or by artio-load in a flow with no
extract step), and emits `run.json` as the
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

No run writes over a file of another. What a run extracts is named for the
contract and the run (`customer-20261228T055400.000000000Z.parquet`), at the
landed prefix, in a transfer and in every mirror. The files of a
`transfer-ingest` keep the names that their sender gave them, in a directory
for each run: `<dest_path>/<run>/` and `<landed_prefix>/<run>/`.

Do not rename a contract while a batch of it is owed or a run's evidence is
pending. The name is its directory under the state directory, where the next
run finds the owed batch, the checkpoint and the landing ledger, and part of
the key by which a destination knows a batch that it has. Under a new name the
owed batch is not offered again, the checkpoint is not found, and a batch that
is loaded a second time is not recognised.

Leave the sender's file and its manifest in place until its `transfer-ingest`
has succeeded. When a run fails with some destinations loaded and others not,
the next `-incremental` run offers the batch again from that file. If the
sender has replaced it by then, the new file is offered in its place, and the
destinations that lacked the earlier one do not get it.

## Run flags

`run` takes `-incremental` (watermark continuation from the latest run),
`-state`, `-bin-dir`, `-env` (or `ARTIO_ENV`: which entry of the contract's
`paths` block to apply), `-source-file` (the file a file source reads on this
run), `-marker` (or `ARTIO_ORCHESTRA_MARKER_FILE`: the JSON control file that released
the run; its `data_file` becomes the source (it must sit beside the control
file or match the contract's source path or pattern, judged on the name and
again with every symlink resolved, and the file opened then is the one read:
artio-extract is handed it open, as an inherited descriptor on Unix or handle
on Windows (`-data-fd`), and never opens the path)
and its records, bytes and digests
are reconciled and recorded under `reconciliation` in `run.json`),
`-business-date`, `-artio-orchestra-context`, `-evidence-out`, `-events-out` (evidence
events streamed one JSON object per line as they happen), `-openlineage-url`
(or `OPENLINEAGE_URL`), `-metrics-push` (or `ARTIO_PUSHGATEWAY`),
`-egress` (or `ARTIO_EGRESS`: the destination's egress policy for this run,
`protected` or `permitted`; `validate` takes it too) and `-allow-delta`.

## What a run reports: data, checkpoint, evidence

A run does three things that settle separately, and records each in
`<run dir>/run-state.json` under the run's id:

| Part | States |
|---|---|
| `data` | `not_committed` (no destination was asked to commit; files that no table names may lie at the landed prefix or in a mirror), `incomplete` (a reader of a destination may see rows: delivery started and did not finish everywhere, or the run was killed in it), `committed`, `nothing_to_commit` |
| `checkpoint` | `not_applicable`, `pending` (data committed, `latest` or the landing ledger not yet recorded), `published` |
| `evidence` | `not_requested` (no Orchestra context), `pending`, `delivered`, `failed` |

The file is there from the start: it is written, as `not_committed`, before
anything that can refuse the run, and before the line on stdout that names the
run and its directory. Just before the first loader is started, for this run's
batch or for one an earlier run left owed, it is changed to `incomplete`, and
synced to the disk; a run that cannot write that starts no loader. So the
record of a run that was killed holds too. A contract that does not load, or a
wrong argument, ends before there is a run, and leaves no file.

The record is about what a reader of the table sees. An extract to the landed
prefix, a transfer, and a mirror that an entry of `catalogs_also` reads leave
files there that no table names until a loader commits them: the run is
`not_committed`, and may be run again. A mirror that no entry of
`catalogs_also` reads is read by its files, so such a run is `incomplete` from
the start of its extract, also when a later step fails; `files_may_lie_in`
names the mirror.

A reverse run keeps the same file, with `data` alone in use: `incomplete` from
the first file it writes at the destination. Nothing guards a second delivery
there. A sealed export's unfinished file that could not be removed is named in
`files_may_lie_in`.

`rows_must_not_be_resent` is true whenever a destination may hold the rows,
and `guidance` says what to do next. `run.json` carries the same record as it
stood when the manifest was sealed (`delivery`, with evidence at most
`pending`, because the bundle attests to `run.json` and is written after it);
`run-state.json` is the record that moves on. The run's metrics are derived
from those two files after they are written: `artio_run_last_data_committed`
(1 means never resend), `artio_run_last_stage_state{stage,state}`, and
`artio_run_last_succeeded`, which is 1 only when nothing is left to do.

Exit codes of `run`: `0` finished; `1` failed (the state file says whether
a destination may show rows); `2` usage; `3` the rows committed and something after
them is pending. **On 3, do not run the window again or resend the rows.**
The message names what is pending:

- evidence: `artio-run evidence retry <run-dir|run-id> -contract <contract.yaml>`
  rebuilds the bundle from the run's own record and writes it, moving no
  data. The contract must be the file the run executed (its digest is
  checked); the Orchestra context and evidence path default to the run's,
  and `-artio-orchestra-context` / `-evidence-out` override them.
- checkpoint: make the state directory writable; the next run of the
  contract records the pending checkpoint (ledger entry, then `latest`)
  before it reads anything, so it continues from the committed batch.
- archive: `artio-run archive <contract.yaml> -to <dir>`.

`latest` is published atomically and read back: a symlink renamed into
place, or, where symlinks are unavailable, a regular file written and
renamed. A failure to publish it is reported, never ignored. An unbounded
read happens only on a verified first run — no `latest` and no run that
recorded success. A `latest` that cannot be read, names something that is
not a run, or names a run whose extract manifest has gone or was altered
stops a run that would continue from it, rather than reading from the wrong
place; so does a missing `latest` beside runs that succeeded.

## The manifest chain

Every run that extracts links its extract manifest to the one before it for
the same contract in the same state directory: the manifest's `chain` holds
the SHA-256 of the previous manifest's file, the run it belongs to and a
status. `run.json` repeats it under `chain`, with a break's detail. The
previous manifest is the one the checkpoint names, the last run that
succeeded and extracted.

| `status` | Meaning |
|---|---|
| `first` | no earlier run in this state directory succeeded with an extract, and no watermark the run read from the destination says otherwise |
| `linked` | `prev_manifest_sha256` and `prev_run` name the run before, whose manifest was checked against its own hash and against the digest its `run.json` recorded |
| `break` | there was an earlier run and it could not be linked to; `break_reason` says why |

Check a contract's whole chain with

    artio-extract verify -chain <state>/<contract>

which exits 1 on a manifest that was edited or is missing, a link that does
not hold, or a recorded break. Past a break, or for part of the history, name
the manifests: `artio-extract verify -chain <oldest> <next> ...`.

What each case does:

- **A failed run** is linked to the run before it, and the next run links past
  it. When an incremental run first delivers a batch an earlier run left owed
  (one of `catalogs_also` had missed it), it links to that batch's manifest,
  because those rows are now in every destination.
- **Reruns, backfills and business dates out of order** link in the order the
  runs happened, not by business date. The link is not part of artio-load's
  batch key, so a window extracted again is recognised as before.
- **Runs of one contract at the same time** link to the same earlier run. The
  chain forks: `verify` notes it and checks both sides, and later runs link on
  from the run that finished last.
- **A sharded or parallel extract** writes one manifest that lists every part,
  and `catalogs_also` loads from that same manifest: one link per run. Kafka
  and connector sources are linked like the others.
- **A previous manifest that is missing or altered** is a `break`
  (`previous_manifest_missing`, `previous_manifest_altered`,
  `previous_manifest_unverified`), as is a `latest` that is missing or damaged
  (`checkpoint_unusable`). The run logs a warning, sets
  `artio_run_last_chain_state{state="break"}` and goes on, as it does when
  other evidence cannot be delivered: a lost manifest cannot be made again,
  and the rows are not at fault. The next run links to this one. One case
  stops the run instead: when no destination records a watermark, the previous
  manifest decides which rows are read, and a missing or altered one is
  refused before anything is read.
- **A state directory that does not outlive its job** (a container without a
  volume) has nothing to link to. A run that continues from the destination's
  watermark records the break `no_local_history`; any other records `first`,
  which speaks for the state directory only. Keep the state directory on a
  volume to have a chain.
- **After upgrading** from a version that did not link, the first run links to
  the last run's manifest. `verify` counts the older ones as unlinked.

Where the chain does not reach:

- Flows with no extract step (`transfer-ingest`, `ingest-only`), and transfer
  and ingest manifests: `run.json` records their digests, and they are not
  linked from run to run.
- The newest manifest, which no later one vouches for yet. Its own `run.json`
  and `latest` do.
- The manifest of a failed run whose batch was not replayed, and the side of a
  fork no later run links to: nothing shows it if that whole run directory is
  removed.
- Runs removed from the oldest end, by retention or otherwise: `verify` says
  where the chain now starts, and cannot say why.
- Somebody who can rewrite the whole state directory. The chain is hashes, not
  signatures: every manifest rewritten from one point on, with its `run.json`,
  verifies. The Artio Orchestra evidence bundle records each manifest's digest
  too, and is outside the state directory when `-evidence-out` puts it there.

## History-scoped DQ verdicts

`row_count_delta_pct_max` reports one of five verdicts, with a `reason` when
it was not a plain comparison: `pass` and `fail` (compared), `warn` (failed,
`on_fail: warn`), `not_applicable` (`first_run`: nothing to compare;
`no_recorded_count`: the earlier runs are of a version that recorded none), and
`indeterminate` (`zero_baseline`, `baseline_damaged`, `baseline_unreadable`:
the comparison could not be made). An indeterminate result follows the
rule's `on_fail`: `fail` stops the run, `warn` records it and goes on. It is
never a pass. The verdicts and reasons are in `run.json`, the evidence
bundle (`dq`, beside `delivery`), the metrics
(`artio_run_last_dq_checks{verdict}`) and the onboarding page.

In `ingest-only` and `transfer-ingest` nothing is extracted, and the count is
the one that the manifest beside the source files states (`output.rows`). It is
held against the rules and the control file before anything is transferred or
loaded, and recorded as `input_rows`. artio-load then counts the rows in the
files and refuses the batch before its commit if they are not that many.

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

Omitting `format` preserves the Iceberg default. Iceberg supports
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
the storage behind its catalog) is `permitted`. A UNC path
(`\\server\share`, `//server/share`, `\\?\UNC\server\share`, or any path
that starts with two separators) and `file://host/...` name another
machine, on every OS, and are not local paths; write a local directory as
`/srv/lake`, `C:\lake`, `file:///srv/lake` or `file://C:/lake`. A local path
is local only on a local disk: the path, or its nearest existing parent, is
inspected (`fstatfs`), and one that is, or is reached through a symlink to, a
network or FUSE filesystem (NFS, SMB/CIFS, 9p, Ceph, an S3 FUSE mount), or a
filesystem not recognised as a local disk, is `protected` too, naming the
filesystem. Linux counts ext2/3/4, xfs, btrfs, zfs, f2fs, bcachefs,
reiserfs, jfs, vfat, exfat, ntfs, tmpfs, ramfs and overlayfs; macOS apfs,
hfs, msdos, exfat and ufs on a local mount; Windows NTFS, ReFS, FAT and
exFAT on a fixed, removable or RAM drive, after links and junctions (a share
or mapped network drive is not); other OSes none. Anything else is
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

## Reverse pipelines

A reverse pipeline reads protected lake data, reveals it under a vault grant
and delivers clear values on premises: a chargeback team's table, a
regulator's file, an acquirer's settlement file. The design is
[ADR 0004](../docs/adr/0004-the-reverse-path.md), section 7. A reverse
contract says `kind: reverse`; `validate` and `run` take it like any other.

```yaml
contract: 1
kind: reverse
name: chargeback-pg
purpose: chargeback                  # the vault's grant must allow it
source:
  catalog: bank-lake                 # a name in the catalogs file
  table: raw.card_txn
  filter: "business_date = '${business_date}' AND txn_type = 'RETURN'"
columns:                             # delivered, in this order
  - {name: txn_id, type: bigint}
  - {name: card_number, type: string,
     reveal: {protection: vault-token, class: pci}}       # column: raw.card_txn.card_number by default
  - {name: first_name, type: string,
     reveal: {protection: encrypt, class: pii, subject_column: customer_id, subject_type: customer}}
destination:
  connection: settlement_pg          # a name in the connections file
  kind: database                     # database | file | kafka
  table: settlement.chargebacks
  mode: replace                      # database: append | replace; file: create | replace
```

A `file` destination takes `path` (relative to the connection's base,
`${business_date}` allowed), `format` (`csv`, `fixed-width` with `widths`
for every column, or `parquet`) and `mode`; a `kafka` destination takes
`topic` and an optional `key` column. `vault-token` and `encrypt` can be
revealed; `pseudonymize` and `mask` are refused (there is no clear value),
and `fpe` is refused until Custody serves its reveal.

The data plane is artio-etl's: `run` writes the artio-etl document the
contract translates to into the run directory and execs `artio-etl run`,
which reads the table, reveals each column where it is read and writes the
destination through its delivery targets (artio-etl's `docs/DELIVER.md`). The
run needs `artio-etl` (PATH or `-bin-dir`), the catalogs file, the
connections file (`-connections-file` or `ARTIO_CONNECTIONS_FILE`, artio-etl's
format) and the vault environment the engine reads: `ARTIO_VAULT_URI`
(Custody's gateway), `ARTIO_KEYRING_URI` and `ARTIO_REVEAL_TOKEN_FILE`, the
run's workload identity token. Artio Orchestra sets the token file for a job
whose `runtime_identity_ref` is a vault workload profile (`provider:
artio-vault` in its identity exchange profiles; artio-orchestra's
docs/design/identity-exchange.md). The profile pins the token's
`artio_purpose`, so a job cannot reveal for a purpose its profile does not
name, whatever its contract says. The token's `sub` is `<project>/<job>`,
which is the principal a grant names. Both vault addresses are https,
certificate and host name verified; plain http is refused, except to a
loopback address when `ARTIO_ALLOW_LOOPBACK_HTTP=1` is set for development
on one host, and a vault's redirect is never followed.

### Egress in reverse

Clear values go only to a destination on premises, the forward policy's
`permitted` side:

| Destination | Policy |
|---|---|
| a connections entry that says `"egress": "permitted"` | permitted |
| a `file` connection whose base is a local directory on a local disk, entry silent | permitted |
| a `file` connection whose base is, or is a symlink to, a network or FUSE mount (NFS, SMB/CIFS, 9p, an S3 FUSE mount) or an unrecognised filesystem, entry silent | protected, naming the filesystem; artio-etl checks the directory each file is written in again at delivery, up to the rename |
| a `file` connection whose base is a UNC share (`\\server\share`, `//server/share`, `\\?\UNC\...`), entry silent | protected: a share is another machine, on every OS |
| a database, SFTP host or Kafka cluster whose entry is silent | protected |
| a cloud location (`s3://`, `gs://`, `abfss://`, ...) whose entry is silent | protected |
| `protected` stated by the entry, the contract's `destination.egress` or the run's `-egress` | protected |

Only the environment's entry can say a destination is on premises; the
contract, written by whoever wants the values, can only tighten it, and so
can the run. A protected destination is refused at `validate`, naming each
clear column:

    refused: egress in reverse: file chargebacks/${business_date}.csv on connection
    partner_bucket is protected (from the default, as "s3://partner/drop" is not a
    local directory); clear values go only to a destination on premises, and this one
    would receive "card_number" (pci, revealed from vault-token)

### Transport for a Kafka delivery

Being on premises says where a destination is, not how the values travel
to it. How a customer's broker is reached is its owner's policy: Artio
enforces within its own boundary and leaves upstream and downstream policy
to the owner, making the choice visible rather than forbidden. So a Kafka
delivery is not refused for its transport; it is recorded, and said when
it leaves anything unencrypted:

| Connection `properties` | Result |
|---|---|
| `tls` other than `true`, `false`, `1`, `0` (any case) or absent: empty, `yes`, `on`, spaces around it | refused at `validate` and before `run` asks a vault: a malformed setting, never read as false |
| `tls_ca` (or a `tls_ca` reference) without `tls` true | refused, for the same reason |
| `tls` true | `transport: tls`, verified against the system roots or `tls_ca`; there is no setting that skips verification |
| `tls` false or absent | `transport: plaintext`, with a warning naming the revealed columns, and SASL PLAIN when it is used |
| `tls` in `propertiesRef` | `transport: unknown`: artio-etl resolves it, artio-run cannot read it |

`validate` prints the transport and any warning; `run` prints the warning
as an `artio-run: warning:` line on stderr and logs it, and `run.json`
records `destination.transport`, `destination.carries_revealed` and
`destination.transport_note`. The rule is artio-etl's own for its kafka
deliveries, which record `transport` and `carriesRevealed` the same way.

### Grants, checked before any row

Every revealed column needs a grant for the run's identity and purpose
(ADR 0004, section 1). `validate` asks each column's vault with the
read-only `POST /v1/reveal/check` (Custody's gateway for `vault-token`,
Keyring for `encrypt`) and prints the grant, its expiry and what is left of
its window; a refusal names the column and the vault's reason code
(`no-grant`, `purpose`, `column`, `class`, `expired`, `identity`). Without a
token (`-reveal-token-file` or `ARTIO_REVEAL_TOKEN_FILE`) `validate` says the
grants were not checked; `run` always checks them, first, and a run with no
token, an unreachable vault or a refusal stops before anything is read. Its
`run-state.json` says `not_committed`; there is no `run.json`.

### Card numbers in bulk: the sealed export

Custody serves at most `bulk_above` card numbers (10,000 by default) to one
run through the per-batch reveal; above it the run is refused with reason
`bulk`. Card numbers in bulk leave only through the sealed export:

```yaml
sealed_export:
  recipient: acquirer-x
  recipient_key: keys/acquirer-x.pub   # MLKEM768-X25519 public key, beside the contract
  path: acquirer/settlement-${business_date}.pan.sealed
  ttl: 24h
```

With it, the contract's `vault-token` column is delivered as the token it is
in the lake, and the run first lists the column's distinct tokens (an
artio-etl step that reads only tokens) and asks Custody's
`POST /v1/reveal/export` to seal token-to-card-number rows to the
recipient's key (HPKE, ML-KEM-768 + X25519). The grant must allow the
purpose and column, and above Custody's export threshold (10,000 rows) the
grant must name two approvers other than the principal: the grant file is
the approval record. The recipient opens the file with their private key
(artio-custody's `envtool -open`); nothing else in the estate can. The
sealed file goes to a local directory connection. It is written beneath the
connection's base, each directory of `sealed_export.path` opened in turn
without following a symbolic link (one on the path is refused before the
vault is asked), and staged and committed in the directory as opened.

### Fail closed

A refusal, an erased subject (410), an unreachable vault, a token or grant
expiring mid-run, or any other failure stops the run, and nothing is left
at the destination under its final name:

- the delivery is staged and committed by artio-etl: one transaction for a
  database, a staging file renamed into place for a file or SFTP, one Kafka
  transaction (consumers read with `isolation.level=read_committed`);
- the sealed file is written beside its final name as
  `.<name>.artio-partial-<run id>`, committed after the delivery has
  committed (link, never overwrite), and removed when the run fails.

The one partial state: if the delivery has committed and linking the sealed
file into place then fails (a local filesystem error), the data is
delivered and the sealed file is not; `run.json` says so
(`destination.committed: true`, `sealed_export.committed: false`) and the
run fails. A process killed outright can leave a `.…artio-partial-…` file,
never a file under its final name.

### run.json

A reverse run's `run.json` (`kind: reverse`) records who ran (the token's
`sub`, issuer, `artio_purpose`, `run_id`, `jti`, expiry: the claims, never
the token), the purpose, each column's grant and vault, the egress decision,
the destination and whether it committed, rows read and delivered, values
revealed and vault requests per column, the sealed export (its request id,
rows, bytes and SHA-256), every step's argv and exit code, and
`audit_join`: every vault request id (the grant checks, each reveal batch,
the export) and the engine run ids the vaults record as `query_id`. An
auditor joins the run to the vaults' `msg = reveal` lines by `request_id`,
and to Orchestra's run by the token's `run_id`. No value, token or subject
is written to run.json or to a log.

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

The evidence bundle (schema 1.1.0) contains the business date, the run's
`delivery` state and its `dq` verdicts (both additive), and API-ready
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

The collector, the Pushgateway (`-metrics-push`) and the OTLP collector are
the customer's observability infrastructure (artio-etl `docs/adr/0004`): an
address that is not `http`/`https`, names no host or carries user info
refuses the run before anything moves; plain `http` to another host is
allowed and warned once; and `run.json` records each one under `telemetry`
as `{kind, origin, transport}` (`openlineage`, `pushgateway` or `otlp`;
`tls` or `plaintext`; the origin only, never the path). Lineage goes through
the proxy rule every Artio HTTPS client follows and follows a redirect only
to the same scheme, host and port.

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

## Roadmap

Considered, and not built:

- **`validate -source`**, checking a contract's columns against a sample of
  the live source. Today `artio-extract sql -schema-only` prints the source's
  columns and fingerprint, and a run stops on drift before it commits.
- **`run -step`**, one step of a flow alone. A failed run is safe to run
  again, and `artio-run evidence retry` and `artio-run archive` finish the two
  steps that can be left after a commit.
- **`scaffold` from a source or a load card**; it takes `-from-manifest` only.

Not planned: a `provision` command (`destination.create_if_absent` creates the
table from the contract), a backfill tool (Artio Orchestra runs backfills, and
`-business-date` sets the day of one run), and `-json` output modes (`run.json`
and the manifests are the machine-readable record).
