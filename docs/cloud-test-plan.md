# Cloud test plan — Databricks, Snowflake, Glue, BigQuery

Budget: under $100. Realistic estimate below is **$28–41 on paid accounts, or
$0–8 using free trials**, and the largest single risk is not a test — it is a
warehouse left running overnight.

## Why these tests exist

Two of the four targets already have code in this repo that **has never touched
a real service**:

- **Unity Catalog column tags** (`snook-load/internal/unity`) — 23 tests against
  a fake HTTP server. The request shape, the create-then-conflict-then-update
  path, tag-key escaping and value normalisation are all exercised; none of it
  has met Databricks.
- **Glue column Parameters** (`snook-load/internal/glue`) — 14 tests against a
  fake Glue API. The read-modify-write is covered; AWS has never seen it.

The other two are scoping questions rather than verification:

- **Snowflake** — no catalog provider exists. The test answers whether the
  Iceberg path reaches it at all.
- **BigQuery** — same, via BigLake.

So the first two tests are worth more per dollar: they either confirm working
code or find the thing a fake server cannot.

## Test matrix

Each target runs the same EMR subset the overnight run used — 4 tables from the
18 (patient, claim, lab_result, billing), which covers strings, decimals, dates,
PII and PCI. 2,000 rows each. Small on purpose: these tests are about whether
the integration works, and the overnight run already proved throughput.

### T0 — the benchmark that becomes the pitch

Run alongside T1 on the same workspace. Ingest the same tables twice, once with
`direct-ingest` and once with an equivalent Spark job, and record wall clock,
DBU and dollars. Three numbers matter: the small-table multiple (where cluster
startup is the whole cost), the row count at which Spark overtakes a single Go
process, and resident memory during an upsert on a large partition.

The third is the one to run even though it will not flatter us — the merge holds
a whole data file in memory today, and a measured number turns that from an
unmentioned weakness into a prioritised fix. See `positioning.md`.

### T1 — Databricks / Unity Catalog (highest value)

| step | what it proves |
|---|---|
| Author 4 contracts through snook-api against a UC-backed source | the SQL schema path against Databricks' own driver |
| `direct-ingest` to a UC Iceberg table | writing to the destination and committing by reference on real object storage |
| Publish classification | table properties survive on a UC catalog |
| Write column tags via Entity Tag Assignments API | **the untested code** — auth, the bare-object body, conflict-then-PATCH, `APPLY TAG` privilege |
| Read back `information_schema.column_tags` | tags actually landed and are bound to the right columns |
| Attach a column mask to `snook_class = 'pci'` | the whole point — a policy binding to what we wrote |

Open questions this settles: whether the Entity Tag Assignments API is GA or
preview on the workspace, whether `tag_value` normalisation (`vault_token`) is
required as predicted, and whether a four-part entity name is accepted as
documented.

### T2 — AWS Glue + S3 (second highest)

| step | what it proves |
|---|---|
| `direct-ingest` to an Iceberg table on S3 with the Glue catalog | the Glue catalog path end to end |
| Publish classification | column Parameters written through the real `UpdateTable` |
| Re-run the pipeline | **the durability claim** — does an Iceberg commit wipe them, as the source reading says? |
| Attach an LF-Tag to a column, then re-run | confirms LF-Tags survive where Parameters do not |
| Athena query with a Lake Formation column policy | a policy binding to the tag |

The re-run is the important step. The claim that Iceberg's Glue catalog rebuilds
column Parameters on every commit came from reading the Java and Go sources; it
has not been observed.

### T3 — Snowflake (scoping)

Snowflake reads Iceberg tables through an external volume and a catalog
integration. The test is whether `direct-ingest` output is readable without a
Snowflake-specific writer: write to S3 with the Glue or REST catalog, then
register it in Snowflake and query. If that works, Snowflake support is
configuration rather than code.

Classification has no obvious home — Snowflake tags are a first-class object
(`CREATE TAG`, `ALTER TABLE ... SET TAG`) and would need a provider like Unity's.
Scope only; not built.

### T4 — BigQuery (scoping)

Same shape via BigLake: write Iceberg to GCS, register as a BigLake table, query.
BigQuery policy tags are the classification equivalent. Scope only.

## Cost estimate

Figures are list price and rounded up. Where a free tier applies I have said so
rather than assuming it, because trials expire and the estimate should hold
without one.

| target | what costs money | estimate |
|---|---|---|
| **Databricks** | Serverless SQL 2X-Small, 4 DBU/hr at ~$0.70/DBU ≈ $2.80/hr. Needed only to read `information_schema` and test a column mask — the tag writes use the REST API and need no warehouse. Budget 3 hrs including idle. | **$8–12** |
| | Workspace storage, a few hundred MB | <$1 |
| **AWS Glue** | Data Catalog: first 1M objects and 1M requests free monthly; this test is a few hundred requests | **$0** |
| | S3 storage + requests, <1 GB | **<$1** |
| | Athena, $5/TB scanned; scans are MB | **<$0.05** |
| | Lake Formation | **$0** |
| **Snowflake** | X-Small warehouse, 1 credit/hr, ~$2–3/credit on Standard. Budget 3 hrs with auto-suspend at 60s. | **$6–9** |
| | Storage, ~$23/TB/month, negligible | **<$1** |
| **BigQuery** | Storage: 10 GB/month free. Queries: 1 TB/month free. This test fits inside both. | **$0** |
| | GCS storage, <1 GB | **<$1** |
| **Cross-cloud egress** | Avoided by keeping each test inside one cloud | **$0** |
| **Spark comparison** | A small Databricks job cluster or serverless job, run alongside T1 to benchmark direct-ingest against Spark on the same tables. See positioning.md — this converts three arguments into three numbers. | **$10–15** |
| | | **$28–41 total** |

Add contingency for a second day of Databricks and Snowflake if a test needs
rerunning: **$46–61 worst case**. Still comfortably under $100.

**Free trials, if acceptable:** Databricks offers a 14-day trial and Snowflake
$400 of credits over 30 days. Using both puts the real spend at **$0–8**, all of
it AWS. I would not plan around them — trials come with constraints (serverless
only, no Unity metastore admin on some tiers) that could block exactly the tag
tests we care about.

### The actual risk

Not the tests. A Databricks SQL warehouse left running is ~$67/day, and a
Snowflake warehouse without auto-suspend is ~$50/day. Both would blow the
budget in 36 hours of inattention. Mitigations, in order of importance:

1. **Auto-suspend at 60 seconds** on both warehouses, set at creation.
2. **A budget alert at $25** on each account before any test runs.
3. Run the teardown script at the end of each session, not at the end of the
   project.
4. Databricks: serverless rather than classic, so there is no cluster to forget.

## What I need from you

Per target, the least-privilege thing that lets the test run:

- **Databricks**: workspace URL, a PAT or service principal, a catalog and
  schema we can create tables in, and `APPLY TAG` on that schema. A SQL
  warehouse id only if you want T1's mask test.
- **AWS**: a role with `glue:GetTable`/`UpdateTable` on one database, S3
  read/write on one prefix, and `lakeformation:AddLFTagsToResource` if we do the
  LF-Tag half.
- **Snowflake**: an account with an external volume pointing at the same S3
  prefix, plus a role that can create a catalog integration.
- **GCP**: a project with BigQuery and a GCS bucket.

Everything runs from this machine against those endpoints; nothing needs to be
deployed into the accounts.

## Sequence

Run in this order, stopping if a target fails to earn its next step:

1. **Glue** first — cheapest, and it settles the durability question that
   affects what we recommend to anyone on AWS.
2. **Databricks** — the largest body of unverified code.
3. **Snowflake**, then **BigQuery** — scoping only, and both are cheap enough to
   run together in one session.
