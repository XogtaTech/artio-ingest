# Cloud test plan — Databricks, Snowflake, Glue, BigQuery

> **Status: the tests below were run.** Glue, BigQuery via BigLake and Snowflake
> landed as **direct writes**; Databricks went through **a hop**.
>
> The local Marquez still holds tables from three of them —
> `artio.glue_protected`, `guide.customers_ebcdic`, `artio.gcp_protected`,
> `default.dbx_protected`, `ingest.dbx_protected`. Those events are the earliest
> runs rather than a complete record: later cloud runs did not all emit to this
> collector, so treat the local lineage as corroboration and not as the log.
>
> The plan keeps its body, because the reasoning is the record of why each test
> was worth its cost and that did not stop being true when the tests passed.
> Read the sentences below about code that "has never touched a real service"
> as describing the position *before* those runs.

Budget: under $100. Realistic estimate below is **$28–41 on paid accounts, or
$0–8 using free trials**, and the largest single risk is not a test — it is a
warehouse left running overnight.

## Why these tests exist

Two of the four targets already have code in this repo that **has never touched
a real service**:

- **Unity Catalog column tags** (`artio-load/internal/unity`) — 23 tests against
  a fake HTTP server. The request shape, the create-then-conflict-then-update
  path, tag-key escaping and value normalisation are all exercised; none of it
  has met Databricks.
- **Glue column Parameters** (`artio-load/internal/glue`) — 14 tests against a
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
unmentioned weakness into a prioritised fix. See `2026-08-positioning.md`.

### T1 — Databricks / Unity Catalog (highest value)

> **Read this before provisioning.** Checked against Databricks' documentation
> in August 2026, and one line of the table below rests on an assumption the
> docs contradict.
>
> **`direct-ingest` writes to a prefix we choose. Unity Catalog does not allow
> that for a managed table.** UC "manages all read, write, storage, and
> optimization responsibilities", data files "are stored in the schema or
> catalog containing them", and "path-based access to Unity Catalog managed
> tables is not supported ... because it bypasses Unity Catalog access
> controls". The write path for an external engine is credential vending: UC
> hands out temporary credentials and the client writes into *the table's own*
> storage — "you must configure access from the client to the storage location
> containing the files and metadata" — and only then commits.
>
> So `landed_prefix` cannot be a bucket we picked when the destination is a UC
> managed table. It has to be that table's storage location, obtained from the
> catalog. That is a change to how the prefix is resolved, not a change to the
> flow, and it should be made before the test rather than discovered during it.
>
> Three more things the docs settle, all of which narrow the test:
>
> - **Write access is managed-Iceberg only.** Foreign Iceberg, managed Delta
>   and external Delta are read-only over the Iceberg REST endpoint
>   (`/api/2.1/unity-catalog/iceberg-rest`). The table under test has to be
>   created as a UC *managed Iceberg* table.
> - **It has to be switched on.** External data access is a metastore setting,
>   and `EXTERNAL USE SCHEMA` has to be granted on the schema. Both are admin
>   actions, so they belong in the provisioning step rather than being found at
>   the first 403.
> - **Predictive optimization is on by default for new accounts**, running
>   `OPTIMIZE` and `VACUUM` against managed tables. Files this platform commits
>   will be rewritten by Databricks on its own schedule. That is correct
>   behaviour once the files are in the managed location — but it means a run's
>   output is not immutable, so any check that reads back exact file paths after
>   a delay will be wrong for reasons that have nothing to do with us.
>
> **There is no external Iceberg table in Unity Catalog.** That was the obvious
> way out — a table whose files live where we choose, governed by UC — and it
> does not exist. Delta has managed and external; Iceberg has managed and
> *foreign*, which is a different thing: a table owned by a catalog outside UC
> (Hive metastore, AWS Glue, Snowflake Horizon), federated in and **read-only in
> Databricks**.
>
> That leaves a real fork, and it is an architectural choice rather than a test
> detail:
>
> | | managed Iceberg | foreign Iceberg |
> |---|---|---|
> | who owns the table | Unity Catalog | us |
> | where files live | UC's storage, vended | our prefix, unchanged |
> | our write path | must resolve the prefix from the catalog | `direct-ingest` exactly as built |
> | Databricks can write | yes | no, read-only |
> | sees a new commit | immediately | after `REFRESH FOREIGN TABLE` |
> | UC compacts our files | yes, predictive optimization | no |
>
> The foreign path costs nothing in the write engine and is worth taking
> seriously, because it makes **T2 the strategic test rather than the cheap
> one**: writing to Glue with `direct-ingest` and federating that catalog into
> UC is the whole Databricks integration, and it exercises the code we already
> have. The managed path is the one that needs a change from us.
>
> The refresh is the part to design around rather than discover. A foreign table
> does not pick up a new snapshot on its own — including over the Iceberg REST
> endpoint — so between our commit and a `REFRESH FOREIGN TABLE`, a Databricks
> reader sees the previous snapshot and nothing says so.
>
> One thing not confirmed: the documented federation sources are Hive metastore,
> Glue and Snowflake Horizon. Whether UC will federate a *generic* Iceberg REST
> catalog — ours — is not stated either way, so Glue is the route we know works.
>
> **Upsert on a foreign table works today, and only because of a bug.**
>
> Databricks is explicit: *"For Iceberg v2, position deletes and equality-based
> deletes aren't supported. Instead, Databricks supports Iceberg v3 deletion
> vectors for row-level deletions."*
>
> Our upsert is copy-on-write, forced there because merge-on-read writes no
> delete file over `add_files` (`docs/repro-iceberg-mor`). Copy-on-write rewrites
> data files and produces **no delete files at all**, so what we commit is
> exactly what Databricks can read. The two limitations cancel out.
>
> That is luck, not design, and it points the wrong way for the optimisation we
> keep wanting:
>
> | what we write | Databricks can read it |
> |---|---|
> | v2, copy-on-write — today | yes |
> | v2, merge-on-read position deletes | **no** |
> | v3, deletion vectors | yes — but iceberg-go writes none over `add_files` |
>
> So "switch upserts to merge-on-read to stop rewriting files" would silently
> make every table unreadable from Databricks, unless it is v3 deletion vectors
> *and* the `add_files` defect is fixed upstream. Both, not either. That is worth
> knowing before the merge path is treated as a straightforward win.
>
> Three smaller constraints on the foreign route, all documented:
>
> - **Only the main branch is readable.** Branching and tagging are not
>   supported, so a write-audit-publish pattern on a branch is not visible from
>   Databricks.
> - **Time travel only reaches snapshots Databricks has already read.** Our
>   history is complete; theirs starts when they first looked.
> - **Refresh is required for consistency, not just freshness.** Foreign tables
>   accessed from external engines "must be refreshed using `ALTER TABLE
>   <table_name> REFRESH` to ensure read/write consistency". A periodic
>   `REFRESH FOREIGN` in a Lakeflow Job is the documented pattern, so the
>   refresh cadence is a thing to agree with whoever consumes the table.
>
> **Open-source Unity Catalog does not retire the tag risk.** Worth trying,
> because a local server would have tested for free what T1 spends money on, and
> the answer is no. Running `unitycatalog/unitycatalog:latest` (v0.5.0, and 0.5.1
> is the newest release):
>
> ```
> 200  /api/2.1/unity-catalog/catalogs
> 200  /api/2.1/unity-catalog/schemas
> 200  /api/2.1/unity-catalog/tables
> 404  /api/2.1/unity-catalog/entity-tag-assignments
> 404  /api/2.1/unity-catalog/iceberg-rest/v1/config
> ```
>
> Catalog, schema and table CRUD are all there. The two surfaces this platform
> actually uses are not: the tag API the classification writer targets, and the
> Iceberg REST endpoint it would write tables through. No release note for any
> version mentions either, so this is not a matter of pulling a newer image —
> they are Databricks-managed features rather than open-source ones.
>
> So the tag-writing test is irreducible: auth, the bare-object body, the
> conflict-then-PATCH flow, `APPLY TAG`, four-part entity names and
> `information_schema.column_tags` can only be settled on a real workspace.
> Budget T1 accordingly rather than hoping to shrink it.
>
> **Apache Polaris is the one worth standing up locally.** It speaks Iceberg REST
> natively, which is the path this platform writes through, and
> `catalogprofile` already lists it as a provider whose behaviour has never been
> exercised against anything but the REST fixture. That would test the write
> path; it would not test Databricks' tag API, because nothing outside
> Databricks implements it.
>
> Two risks the docs leave open, which is itself worth knowing:
>
> - **Client lineage.** Databricks recommends "Iceberg client version 1.9.2 and
>   above", which is the *Java* client. `iceberg-go` is a separate lineage and
>   no compatibility statement covers it. T1 is therefore also the first test of
>   whether UC accepts what iceberg-go emits.
> - **Row-level deletes are undocumented for external writers.** Nothing states
>   whether an external client may write deletion vectors or positional deletes
>   to a managed Iceberg table. Given that iceberg-go writes no delete file at
>   all over `add_files` (see `docs/repro-iceberg-mor`), the upsert path on UC is
>   doubly unproven and should be measured, not assumed.


| step | what it proves |
|---|---|
| Author 4 contracts through artio-ingest-api against a UC-backed source | the SQL schema path against Databricks' own driver |
| `direct-ingest` to a UC Iceberg table | writing to the destination and committing by reference on real object storage |
| Publish classification | table properties survive on a UC catalog |
| Write column tags via Entity Tag Assignments API | **the untested code** — auth, the bare-object body, conflict-then-PATCH, `APPLY TAG` privilege |
| Read back `information_schema.column_tags` | tags actually landed and are bound to the right columns |
| Attach a column mask to `artio_class = 'pci'` | the whole point — a policy binding to what we wrote |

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
| **Spark comparison** | A small Databricks job cluster or serverless job, run alongside T1 to benchmark direct-ingest against Spark on the same tables. See 2026-08-positioning.md — this converts three arguments into three numbers. | **$10–15** |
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
