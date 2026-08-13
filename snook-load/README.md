# snook-load

Go-native Iceberg and Delta ingest: commit landed Parquet files without Spark
or a JVM. Part of the xogtatech data tooling family:
snook-decode → snook-extract → snook-ship → snook-load.

## Modes

- **`snook-load append`** — zero-rewrite ingest for Iceberg or Delta. Parquet
  files must already be in table-reachable storage. Iceberg uses an AddFiles
  snapshot; Delta uses append actions in a versioned transaction log.
- **`snook-load upsert`** — copy-on-write CDC apply: builds the key set
  from the change batch, prunes the table's data files by column
  min/max bounds on the key, rewrites only affected files with matching
  rows dropped, and commits (replaced files + rewritten files + batch
  files) atomically in one `ReplaceDataFiles` update snapshot. This mode is
  Iceberg only. General SCD and merge processing belongs in the transform
  layer.

Iceberg is read-write in this platform, not append-only. The current upsert
strategy is copy-on-write and works with Iceberg table format versions 1, 2,
and 3. `iceberg-go` v0.6.0 also provides `RowDelta`, equality deletes,
position deletes, and merge-on-read delete operations for format-v2+ tables.
Those APIs are suitable for a future opt-in merge-on-read strategy, where
lower write amplification is worth the added read amplification and delete-file
compaction requirements. They do not replace the current atomic update path.

## Formats and catalogs

| Table format | Catalog provider | Append | Upsert |
| --- | --- | --- | --- |
| Iceberg | REST, Polaris, Unity Catalog, Glue, SQL, Hive | Yes | Yes |
| Delta | Direct path (`file`, `s3`) | Yes | No |
| Delta | Unity Catalog with resolved `delta.table-uri` | Yes | No |

Polaris and Unity Catalog's Iceberg interfaces are normalized to the Iceberg
REST protocol while their provider identity remains in the ingest manifest.
For Unity Delta, a trusted catalog adapter must resolve the table location and
temporary storage credentials before invoking `snook-load`; pass the location as
`delta.table-uri` in catalog properties. The Unity endpoint remains
`-catalog-uri` for identity and audit.

## Classification in the catalog

The contract knows which columns are personal data and what, if anything, is
done to them. `snook-load` publishes that after the rows commit, so the systems
that could act on it — access policies, discovery tooling, people writing
queries — can see it.

**Table properties**, on every Iceberg catalog: one entry per column under
`snook.classification.`, plus the column list, the contract name, and the
unprotected list. Destination names throughout, because a policy binds to what
the table calls a column. Idempotent — an unchanged classification commits
nothing, so the table history keeps meaning something. A column the contract
stops classifying is tombstoned as `declassified` rather than deleted;
iceberg-go cannot remove a property through a transaction, and the tombstone is
better history anyway.

**Unity Catalog column tags**, when configured. Properties are portable but they
are not what governance binds to: a Unity column mask or row filter attaches to
a column *tag*, and a policy written against a property matches nothing. Tags go
through the Entity Tag Assignments API, which needs no SQL warehouse:

    export SNOOK_UNITY_HOST=https://<workspace>.cloud.databricks.com   # no /api suffix
    export SNOOK_UNITY_TOKEN=<PAT or OAuth M2M token>

Three keys per column — `snook_class`, `snook_protection`, `snook_contract` —
because a policy binds to a key and a value, so `snook_class = 'pci'` is a rule
someone can write while a packed `pci:vault-token` string is one they must parse.
Protection is tagged even when it is `none`: a mask policy over PII wants to skip
already-tokenized columns and a reviewer hunting exposure wants the opposite.

Two constraints worth knowing. Unity prohibits `. , - = / :` in tag values, so
`vault-token` is normalised to `vault_token`; without that the obvious value is
rejected outright. And a column is identified by its four-part name, so the
contract's `destination.table` must include the catalog — a two-part table is
refused rather than having a catalog guessed for it, because guessing would tag
a same-named table in a different catalog and the policy binding to it would
protect the wrong data while appearing to work.

Writing tags requires `APPLY TAG` on the entity plus `USE SCHEMA` and
`USE CATALOG`, or ownership. A failure here does not fail the run — the rows are
committed and correct — but it is reported, and the next run retries, because the
tags are derived from the contract rather than accumulated.

The open-source Unity Catalog (unitycatalog.io) has no tag support at all: its
API defines no tag paths and its column model has no tag field. This is a fact
about that product, not a gap here.

**Glue column Parameters**, on the `glue` provider. Glue's `Column` carries a
`Parameters` map, which is genuine column-level metadata rather than a table
property that leaves the reader to work out which column it meant. Credentials
come from the default AWS credential chain — the same one the S3 and DynamoDB
paths already use — and `region` / `glue.catalog-id` are read from catalog
properties when set.

Three keys per column: `snook.class`, `snook.protection`, `snook.contract`.
Unlike Unity, Glue takes values as written, so `vault-token` survives verbatim
and what is in the catalog matches what is in the contract.

The care here is in the write, not the read. Glue has no "update this column"
call; the only way in is `UpdateTable`, which **replaces the whole table
definition**. Every write is therefore a read-modify-write, and anything dropped
on the way through is deleted from the catalog. Two consequences are handled
explicitly: parameters belonging to other tools are preserved rather than
overwritten, and the table's own `Parameters` are carried across intact —
losing `metadata_location` would detach the Glue entry from the Iceberg table it
describes. Partition keys are classified too, since a partition column can be
personal data.

Nothing is sent when nothing changed: an unnecessary `UpdateTable` is a needless
chance to clobber something and, on an Iceberg-backed table, a needless conflict
with whatever else is committing. `SkipArchive` is set, because a table is capped
at 100,000 versions and republishing a classification on every ingest would spend
that budget on metadata that rarely changes.

**These parameters are a cache, not a record — on an Iceberg table.** Iceberg's
Glue catalog rebuilds the column list from the Iceberg schema on every commit and
overwrites each column's `Parameters` with a fixed three-entry map
(`iceberg.field.id` / `.optional` / `.current`). It is a construction, not a
merge — the existing map is read only to recover a field id and then discarded —
and this is true of both the Java `GlueCatalog` and `iceberg-go`. Iceberg also
sets `glue.skip-archive` by default, so the clobbered values cannot be recovered
from Glue's version history either.

The practical effect: they are written after each ingest, so they are correct
immediately after a run of this pipeline, and erased by any commit from another
writer until the next run. `snook-load` says so at runtime whenever the table is
Iceberg-backed, rather than leaving someone to discover metadata that is
intermittently missing.

On a non-Iceberg Glue table with no other writer, they are durable.

**Lake Formation LF-Tags** are the durable mechanism on AWS: they live in Lake
Formation's own store rather than in the Glue table entry, so an Iceberg commit
cannot touch them, and they are what LF access policies actually bind to. They
are not written here. Assignment requires every tag key and its permitted values
to be registered in advance (`CreateLFTag`, then an `ASSOCIATE` grant), which is
a decision about who owns that registry rather than a line of code.

Required IAM: `glue:GetTable` and `glue:UpdateTable` — each needing the table,
database and catalog ARNs together, not the table ARN alone. On a Lake
Formation-managed catalog the LF `ALTER` permission on the table is a second,
independent gate.

S3 Delta commits require `delta.log-store-table=<dynamodb-table>` in catalog
properties. `snook-load` refuses S3 Delta writes without it, because object-store
rename alone is not a safe multi-writer transaction. An optional `region`
property overrides the AWS SDK region. The current Delta adapter supports
existing tables using protocol reader/writer version 1 and rejects newer table
features through `delta-go` protocol checks.

## Chain of custody

Both modes consume a snook-extract manifest (`-input-manifest`): input file
digests are re-verified before ingest, the schema fingerprint is compared,
and the ingest manifest records the input manifest's `self_sha256` —
closing the extract → transfer → ingest chain end to end.

## Design rules

- No transformations. Change capture only.
- Append is the default ingestion contract. SCD is produced upstream by the
  transform layer and appended as table-ready data.
- Iceberg updates use atomic copy-on-write snapshots today. RowDelta
  merge-on-read is a distinct optimization for format-v2+ tables, not a
  requirement for update support.
- CoW performance lives on pruning: partition and/or sort tables by the
  merge key. The degenerate case (keys scattered across all files) is a
  table-layout problem and is reported, not hidden.
- Catalog properties are accepted through `PUSHPARQ_CATALOG_PROPS`; `snook-run`
  uses this path so resolved secrets do not appear in process arguments.
