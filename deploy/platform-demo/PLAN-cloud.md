# The next run: the same platform, cloud targets

The four days and the stream ran against a lake on this machine — MinIO
behind an Iceberg REST catalog. The next run lands the same contracts,
the same pipelines and the same Raaga graph on a cloud lake, and nothing
about the platform changes except where the tables live. That is the
point to prove: the target is a property of the contract's destination,
not of the platform.

## What the tools already do

| Tool | Cloud reach today | How it is told |
|---|---|---|
| snook-load | catalogs: `rest`, `polaris`, `unity` (Databricks), `glue` (AWS), `sql`, `hive`; object stores: S3, ADLS Gen2, GCS (iceberg-go's gocloud FileIO) | `destination.catalog.provider` in the contract; store credentials in the catalog properties (`s3.*`, `adls.*`, `gcs.*`) from `props_ref: env:…` |
| snook-run | every flow; `extract-transfer-ingest` runs snook-ship between the extract and the load | the contract's `transfer:` block (`provider`, `bucket`, `auth_ref`) |
| snook-ship | Azure Data Lake Gen2 (SAS, service principal), S3 (access key, IAM role), GCS (HMAC, service account), S3-compatible | flags; credentials from Vault or the environment |
| snooketl | catalogs `rest`, `glue`, `hadoop`; the same FileIO for the stores | `etl/connections.json` catalog entries (`kind`, `warehouse`, `properties`) |
| Raaga | master, agent, Postgres as Helm charts; per-cloud Terraform overlays; External Secrets; a `CONTAINER` runtime | `raaga/deploy/` |
| Custody, Keyring | Dockerfiles; Postgres primary and standby | compose today; a managed Postgres in the cloud |

## Two shapes, in order

**Shape A — the lake in the cloud, everything else here.** Sources, Raaga,
Custody, Keyring and the snook binaries stay on this machine; the bronze,
silver and gold tables go to a cloud bucket under a cloud catalog. This is
the run to do first: it changes one thing, and it is the thing the demo
claims — the destination is the contract's business. Tokens and keys never
leave the machine; only protected data does, which is the whole argument
for protecting it on the way in.

**Shape B — the platform in the cloud.** Raaga's master and agent, Custody
and Keyring on Kubernetes from `raaga/deploy`, a managed Postgres for each,
the sources reached over a private link. A separate run, after A, with its
own plan; it is a deployment exercise, not a data one.

## Shape A, by target

The recommendation is AWS first, because both the loader and snooketl talk
to Glue natively, so silver and gold run against the cloud catalog with no
intermediary. The others are real options and each needs one more moving
part.

| Target | Catalog | Store | What is needed beyond credentials |
|---|---|---|---|
| **AWS** (first) | AWS Glue Data Catalog, `provider: glue` | S3 | a bucket, a Glue database; an IAM principal with S3 read/write on the bucket and Glue create/get/update on the database |
| Azure | an Iceberg REST catalog fronting ADLS (Apache Polaris or Lakekeeper, run here or there); snook-load's `polaris` provider | ADLS Gen2, `adls.*` properties or snook-ship with a SAS | the REST catalog itself; snooketl reads it as `rest` |
| Databricks | Unity Catalog, `provider: unity` (`SNOOK_UNITY_HOST`, `SNOOK_UNITY_TOKEN`) | the workspace's external location (S3 or ADLS) | a catalog and schema, an external location; snooketl would read through Unity's Iceberg REST endpoint as `rest` |
| GCP / BigQuery | BigLake: Iceberg on GCS, the tables registered in BigLake and queried from BigQuery (run before — `docs/cloud-test-plan.md`, direct writes; `snook.gcp_protected` is in the local Marquez); the catalog is BigLake Metastore's Iceberg REST endpoint, `provider: rest` | GCS, `gcs.*` properties | a project with BigQuery, a bucket, a service-account key; BigQuery policy tags are the classification equivalent. Bigtable is not involved: BigQuery is not backed by it, and neither tool reads or writes Bigtable |

## What changes in the repo (Shape A, AWS)

1. **A cloud profile in `env.sh`.** `SNOOK_TARGET=aws` selects
   `CATALOG_PROPS` and `SNOOK_S3_PROPS` for S3 and Glue (region, and the
   credentials by reference) instead of MinIO; the default stays local. The
   values come from `.state/cloud.env`, git-ignored, mode 600, never in
   the repo or a chat.
2. **The catalog, registered in the snook UI** under a new name
   (`aws-glue`, provider glue, `props_ref: env:CATALOG_PROPS`), and each
   contract's destination re-pointed at it — edited in the UI, as on day 4,
   with the landed prefix on the bucket (`s3://<bucket>/landed/<table>`).
   The tables are created on the first run, partitioned by the business
   day, as now.
3. **snooketl's catalogs file**: a `glue` entry with the warehouse on the
   bucket and the same properties; the silver and gold pipelines name it
   as their catalog — one field per target, edited in the editor.
4. **Probes and evidence**: the same probes against the cloud catalog; the
   Glue database and the bucket listed by the AWS CLI into `evidence/cloud/`;
   the guide gains a section, the distribution guide a page.
5. **Raaga**: unchanged. The estate's phases are the same; the jobs are the
   same; only the contracts and pipelines they run were edited.

Pre-checks before the run, each a few minutes and each with a definite
answer:

- snook-load against Glue: create a table from a written file with an
  identity partition, evolve its schema (day 4's `LOYALTY_TIER`), replace a
  partition — the three operations the days need. iceberg-go's Glue catalog
  is the seam; if a commit shape it does not support turns up, that is a
  finding and the REST-catalog route (Polaris on S3) is the fallback.
- snooketl reading Glue: a probe over one table.
- The name mapping and field-id checks from day 4 behave the same on S3:
  they are properties and file contents, not store features, but it is
  cheap to see.
- Transfer time: a day's profile snapshot is about 4.7 GB of Parquet; four
  days of three sources and the stream is roughly 25 GB up. On this
  machine's uplink that is the pacing item, not the compute.

## The run

The fifth pass, from nothing, against the cloud lake: `estate.sh purge`
leaves MinIO empty and the cloud bucket untouched; days 1 to 4 and the
stream go exactly as the guide describes them, with the same operator
actions and control files. Expect the same eleven minutes of platform time
a day plus the upload; the first day includes the pre-checks. Tear-down at
the end is a choice: the bucket and the Glue database can stay as the
demo's cloud copy, or be dropped with two commands recorded in the runbook.

## Credentials, and how to hand them over

Nothing goes through the chat. Put the values in
`snook/deploy/platform-demo/.state/cloud.env` (the directory is git-ignored;
`chmod 600`), and say which target is set. The run reads them by reference
the way it reads every other secret here.

For AWS (Shape A, first):

    AWS_REGION=…
    AWS_ACCESS_KEY_ID=…              # or an AWS_PROFILE that resolves to a role
    AWS_SECRET_ACCESS_KEY=…
    SNOOK_CLOUD_BUCKET=…             # a bucket for this demo alone
    SNOOK_GLUE_DATABASE=…            # e.g. snook_demo

The principal needs: on the bucket, `s3:ListBucket`, `s3:GetObject`,
`s3:PutObject`, `s3:DeleteObject`; on Glue, `glue:GetDatabase`,
`glue:CreateTable`, `glue:GetTable`, `glue:GetTables`, `glue:UpdateTable`,
`glue:DeleteTable`. A dedicated bucket and database, so the tear-down is
a deletion of two things and nothing shared is touched.

For the others, when their turn comes: Azure — storage account, container,
a SAS or a service principal (tenant, client id, secret), and the REST
catalog's URL and credential; Databricks — workspace host, a token,
catalog, schema and external location; GCP — project, bucket, a
service-account JSON, and the REST endpoint.

## What could go wrong, said now

- Glue is the least tested catalog in these tools; the pre-checks are
  there to find out early, and Polaris-on-S3 is the fallback that keeps
  the day's shape.
- Upload time on the profile snapshot dominates the day; a slow uplink
  makes a 15-minute day a 45-minute one. Nothing to fix, only to expect.
- The Keyring subject keys and the Custody vault stay here. A reader in
  the cloud sees ciphertext, tokens, pseudonyms and masks, and can join on
  them; that is the demonstration, and the guide will say so plainly.
