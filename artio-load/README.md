# artio-load

Go-native Iceberg ingest, with an append-only Delta adapter behind a build
tag: commit Parquet files without Spark or a JVM. Part of the xogtatech data
tooling family: artio-decode, artio-extract, artio-ship, artio-load.

## Modes

- **`artio-load append`**: ingest without re-encoding. Files the extract left
  on this machine are pushed to `-object-prefix` through the table's own
  FileIO and catalog credentials, streamed with the table's Iceberg field id
  stamped on every column and nothing else changed (the same row groups,
  codec, footer version and key-value metadata). A name already holding other
  bytes is left alone and the file lands beside it as
  `<stem>-<digest>.parquet`; so does the stamped copy of a file the extract
  wrote straight into the table's location. A file that already carries field
  ids is pushed as it is.
  `-object-prefix @table` names no location: the catalog is asked where the
  destination table's data goes — `write.data.path` when the table names one,
  `<location>/data` otherwise — which is the only prefix a Unity Catalog
  *managed* table accepts, since Unity assigns the location and refuses a
  commit naming files under the `_iceberg` metadata subtree its location
  points at. Under `-create-if-absent` the table is created first and the
  location the catalog assigns is the one used; without it, a table the catalog
  does not have is refused with what to do about it. A batch held anywhere else
  — another prefix, another cloud — is streamed in through the two FileIOs
  rather than referenced where it is.
  Iceberg commits one AddFiles snapshot; Delta writes append actions to the
  transaction log. A part with no rows is skipped, and an input manifest with
  no rows still writes an ingest manifest saying nothing was committed.
- **`artio-load snapshot`**: an append that owns one partition. With
  `-partition-column` and `-partition-value`, the rows of that partition
  leave and the batch's files join in a single commit, so a day's full
  snapshot loaded twice is one day's rows. The table must be partitioned by
  the named column (it is created that way under `-create-if-absent`).
  Iceberg only.
- **`artio-load upsert`**: copy-on-write CDC apply. It builds the key set
  from the change batch, prunes the table's data files by column
  min/max bounds on the key, rewrites only affected files with matching
  rows dropped, and commits (replaced files + rewritten files + batch
  files) atomically in one `ReplaceDataFiles` update snapshot. When pruning
  eliminates nothing, the keys are handed to Iceberg as a delete predicate
  in one merge commit instead. Iceberg only.
- **`artio-load catalog`**: read-only browsing for authoring. With only
  `-catalog-uri` it lists namespaces; `-namespace` lists tables; `-table`
  reports whether the table exists and its columns. Output is JSON.
  Credentials come from `PUSHPARQ_CATALOG_PROPS_FILE`, never argv.

Iceberg is read-write in this platform, not append-only. The current upsert
strategy is copy-on-write and works with Iceberg table format versions 1, 2,
and 3. The predicate path honours the table's `write.delete.mode`, but a
merge-on-read delete over files added by `add_files` (every file this loader
writes) committed zero delete files and reported success under `iceberg-go`
v0.6.0 (`docs/repro-iceberg-mor`; not re-measured on the v0.8.0 fork this
loader now uses), leaving both versions of every superseded row. The loader detects
that case, says so, and rewrites copy-on-write instead. Merge-on-read remains
a future opt-in strategy, not the current one.

## Formats and catalogs

| Table format | Catalog provider (`-catalog-provider`) | Append | Snapshot | Upsert |
| --- | --- | --- | --- | --- |
| Iceberg | `rest`, `polaris`, `unity`, `glue`, `biglake`, `sql`, `hive` | Yes | Yes | Yes |
| Delta | `path` (`-catalog-uri` is a `file` or `s3` table URI) | Yes | No | No |
| Delta | `unity` with resolved `delta.table-uri` | Yes | No | No |

The default `-catalog-provider` is `rest`. Polaris and Unity Catalog's Iceberg interfaces are normalized to the
Iceberg REST protocol while their provider identity remains in the ingest
manifest. For Unity Delta, a trusted catalog adapter must resolve the table
location and temporary storage credentials before invoking `artio-load`; pass
the location as `delta.table-uri` in catalog properties. The Unity endpoint
remains `-catalog-uri` for identity and audit.

A `hive` catalog on a kerberised cluster (a Cloudera CDP one) takes the
gateway's client configuration directory and a keytab in `-catalog-props`:
`hadoop.conf-dir`, `kerberos.principal`, `kerberos.keytab` and
`kerberos.krb5-conf`. The metastore is then reached over SASL and HDFS with
Kerberos, through an HA nameservice and into encryption zones; the root
README's *Supported platforms* says what is read and what is refused.

**Delta is a separate build.** `rivian/delta-go` depends on `arrow/go/v14`
and the Iceberg path on `arrow-go/v18`; both register `Flight.proto` and
linking them together panics at process start. The default binary therefore
has no Delta support and refuses a Delta table with a message saying so;
`go build -tags delta ./cmd/artio-load` produces a Delta-capable binary. S3
Delta needs `delta.log-store-table=<dynamodb-table>` in catalog properties
(and honours an optional `region`); the adapter opens existing tables only.

The same conflict means the Delta tests run package-scoped — `go test -tags
delta ./internal/delta/`, never `./...`, which panics before the first test.
Among them is the store contract: every URI scheme either offers a commit
primitive the adapter can use or is refused with what is missing named, so a
store nobody has thought about cannot be quietly let through to a log two
writers could both win.

**BigLake** is Google's Iceberg REST catalog. Provider `biglake` opens it over
REST with a refreshing Google OAuth2 token: the service-account key named by
the `gcp.credentials-file` property or `GOOGLE_APPLICATION_CREDENTIALS`, else
Application Default Credentials. `gcp.project` (or the key's project) sets the
billing-project header; `warehouse` defaults to
`bl://projects/<project>/catalogs/<gcp.catalog>`; `-catalog-uri` may be empty.
The same key is handed to the GCS FileIO. On Glue, `glue.region`,
`glue.access-key-id` and friends (or their `s3.` equivalents) are exported to
the AWS environment when it is unset, so FileIO and catalog agree.

## What each catalog can be asked to do

Some of what the platform needs to know, the catalog will tell it: a table's
format version is in its metadata, and an Iceberg REST catalog lists its own
endpoints at `/v1/config`, which is how a read-only catalog is refused before a
run rather than during one. Those answers are asked for when they are needed and
are always current.

The rest is folklore, and it is written down in `artio-catalog`, a module
this loader and the ETL engine both read — they had been keeping separate
copies of it, which had already drifted. `internal/catalogprofile` remains the
one place this loader asks about a catalog, whether the answer is a shared fact
or this loader's own policy about which providers it offers.
Unity Catalog refuses an update that adds more than one snapshot, and refuses a
commit carrying `schema.name-mapping.default`. Neither is in the Iceberg
specification, neither is reported by `/v1/config`, and both were found by
committing against a live workspace and reading the error. So each entry records
what we believe, how it was arrived at (`default` or `experiment`) and, for an
experiment, the day it was last confirmed. The commit path reads that table
rather than comparing provider names, so a restriction is stated once.

A claim of that kind decays — the provider changes, the note stays, and the
platform goes on working around a restriction that was lifted. So the
experiments are runnable:

```bash
go test ./internal/ice -run Conformance -v
```

which checks the local Hadoop catalog and lists every provider it could not
reach. To check a real one, name it:

```bash
ARTIO_CONFORMANCE_PROVIDER=unity \
ARTIO_CONFORMANCE_URI=https://…/api/2.1/unity-catalog/iceberg \
ARTIO_CONFORMANCE_TABLE=main.artio_conformance \
ARTIO_CONFORMANCE_PROPS='token=…,warehouse=…' \
ARTIO_CONFORMANCE_FILE=s3://…/incoming.parquet \
go test ./internal/ice -run Conformance -v
```

The probes perform the real operations — a removal and an addition committed
together, an append carrying the default name mapping — and fail when the
catalog disagrees with the table. What the run could not verify is printed
rather than passed over, because "nothing has rechecked Unity since September"
is the thing worth knowing.

## Classification in the catalog

The contract knows which columns are personal data and what, if anything, is
done to them. artio-run passes that as `-classification name=class:mode[,...]`
and `-contract-name`, and `artio-load` publishes it after the rows commit, so
the systems that could act on it (access policies, discovery tooling, people
writing queries) can see it.

**Table properties**, on every Iceberg catalog: one entry per column under
`artio.classification.column.`, plus `columns`, `contract`, `unprotected`
and an `updated-at` written only when something changed. Destination names throughout, because a policy binds to what
the table calls a column. Idempotent — an unchanged classification commits
nothing, so the table history keeps meaning something. A column the contract
stops classifying is tombstoned as `declassified` rather than deleted;
iceberg-go cannot remove a property through a transaction, and the tombstone is
better history anyway.

**Unity Catalog column tags**, when configured. Properties are portable but they
are not what governance binds to: a Unity column mask or row filter attaches to
a column *tag*, and a policy written against a property matches nothing. Tags go
through the Entity Tag Assignments API, which needs no SQL warehouse:

    export ARTIO_UNITY_HOST=https://<workspace>.cloud.databricks.com   # no /api suffix
    export ARTIO_UNITY_TOKEN_FILE=/run/secrets/unity-token   # owner-only file holding the token
    # or, for a service principal, instead of the token:
    export ARTIO_UNITY_CLIENT_ID=<client id> ARTIO_UNITY_CLIENT_SECRET_FILE=/run/secrets/unity-secret

The token and the client secret are read from those files; `ARTIO_UNITY_TOKEN`
and `ARTIO_UNITY_CLIENT_SECRET` as plain variables are refused unless the
loader runs with `-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1`.

`ARTIO_UNITY_HOST` must be exactly the workspace's https origin: no userinfo,
path, query or fragment, no port other than 443 (unless
`ARTIO_UNITY_ALLOW_PORT=1`), and not a loopback, link-local or cloud-metadata
address. Anything else is refused at startup, because this is where the
credential is sent. Redirects are followed only to the same scheme, host and
port.

The client credentials are exchanged for a bearer through the workspace's
`/oidc/v1/token` with scope `all-apis`, cached and renewed a minute before it
expires; the secret travels only in that request's body. A static token, when
set, is used as it stands and nothing is minted.

Three keys per column — `artio_class`, `artio_protection`, `artio_contract` —
because a policy binds to a key and a value, so `artio_class = 'pci'` is a rule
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

Three keys per column: `artio.class`, `artio.protection`, `artio.contract`.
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
writer until the next run. `artio-load` says so at runtime whenever the table is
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
properties. `artio-load` refuses S3 Delta writes without it, because object-store
rename alone is not a safe multi-writer transaction.

## Chain of custody

Every mode consumes a artio-extract manifest (`-input-manifest`). Upsert
re-verifies the input files' digests before ingest; every mode compares the
manifest's schema against the table's, and the ingest manifest
(`-ingest-manifest`, default `<input-manifest>.ingest.json`) records the input
manifest's `self_sha256`, closing the extract, transfer, ingest chain.

Two names for the batch go into the Iceberg snapshot summary, and a run
matching either anywhere in the table's history exits 0 with "batch already
applied", saying which one matched. The first is the SHA-256 of the input
manifest file, which stops a retried ingest step over the manifest still on
disk. The second is the **batch key**: the table, extract mode, predecessor
manifest, watermark and row count, hashed — the window the batch covers rather
than the file that described it. The predecessor counts only when the caller
of artio-extract named it. artio-run links every manifest to the run before
it, which is not where the window starts, and says so with `-run-chain`; the
key then leaves it out, so the same window extracted again after another run
is still the same batch.

The second exists because the first cannot see the case the guard is for. A run
that commits and then dies before recording that it did leaves the watermark
where it was, so the operator's rerun extracts the same window again — and that
manifest differs from the first in `started_at`, `completed_at` and the run id
in its output path, so it hashes differently. Under the file digest alone the
rows go in a second time. The batch key is derived only from what two
extractions of one window agree on, so the rerun is recognised.

A load with no watermark has no window and therefore no batch key; the file
digest is then the only guard, which covers a retried step and not a rerun.
Both keys are matched over the current branch's ancestry, so expiring snapshots
faster than a batch might be retried removes the guard for those batches — the
table's expiry policy and the retry policy are one decision.
Commit conflicts (two writers on one parent snapshot) are retried up to five
times with backoff after reloading the table, since only the REST catalog
wraps them for `iceberg-go` to retry itself. Files an upsert wrote before a
commit that never happened are deleted on the way out rather than left for
`add_files` discovery to turn into duplicate rows.

## Tables and schema

- `-create-if-absent` creates the table from the first Parquet file's schema
  when the catalog does not have it. Only a contract sets it; creating a
  table in a governed catalog is a decision, not a convenience.
- `-schema-evolution none|add|force` (default `none`) says what to do when
  the file carries columns the table lacks: refuse and name the setting, add
  them, or also permit changes Iceberg classes as incompatible. The table's
  name mapping is brought up to its schema before every commit, because files
  committed by `add_files` carry no field ids and a column missing from the
  mapping reads as null in every engine. A file that does carry field ids is
  checked against the table's before anything is uploaded. Every file is
  given the table's field ids as it is pushed, whatever the catalog: the
  Iceberg spec expects data files to carry them and keeps the name mapping as
  the fallback for files written before the table. Unity refuses the mapping,
  so a table whose files had none failed every query, and Impala 4.5
  (Cloudera Base 7.3.5) refuses a partitioned table's files without ids as
  "migrated". The mapping is still kept up to date for any older file.
- `-dq '<json rules>'` evaluates the contract's column-scoped artio-dq rules
  over the incoming files before the commit, reading each file from where it
  is (local or through the table's FileIO). A failed rule leaves the table
  untouched. artio-run sends this for flows that run no extract step.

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
- Catalog properties are accepted through `PUSHPARQ_CATALOG_PROPS` (or
  `-catalog-props`), as `k=v[,k=v]` or a JSON object, the latter because a GCP
  key is a JSON document that a comma split would shred. Properties that carry
  a credential (a key naming a secret, an access key, a session token, a
  password, a credential or a private key) are a secret: they are read from
  the owner-only file `PUSHPARQ_CATALOG_PROPS_FILE` names, refused in the
  plain variable unless `-allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1` is
  given (with a warning), and refused on `-catalog-props` always. Properties
  without one (`s3.endpoint`, `s3.path-style-access`, a warehouse) are
  configuration and may stay in the plain variable or on the flag.
  `artio-run` hands them over as `PUSHPARQ_CATALOG_PROPS_FILE`.
- Exit code 2 is a usage or configuration error, 1 a failed run, 0 success
  (including "nothing to do").
