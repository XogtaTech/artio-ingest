# The next runs: bronze pushed to the cloud, silver and gold computed there

Two runs, in order. The first moves the lake: ingestion stays on this
machine and lands bronze on a cloud lake. The second moves the compute for
silver and gold: snooketl runs in the cloud, reading the bronze that is
already there and the cloud sources it needs, and Raaga dispatches it
there the way it dispatches to this machine now. Nothing about the
contracts, the pipelines or the graph changes shape in either; what
changes is where a destination lives and which agent a job lands on.

## What the tools already do

| Tool | Cloud reach today | Told how |
|---|---|---|
| snook-load | catalogs `rest`, `polaris`, `unity` (Databricks), `glue` (AWS), `sql`, `hive`; stores S3, ADLS Gen2, GCS through iceberg-go's FileIO. BigQuery through BigLake's Iceberg REST endpoint — run before, `docs/cloud-test-plan.md` | `destination.catalog.provider` and `landed_prefix` in the contract; store credentials as catalog properties (`s3.*`, `adls.*`, `gcs.*`) by reference |
| snook-run | every flow; `extract-transfer-ingest` puts snook-ship between the extract and the load | the contract's `transfer:` block |
| snook-ship | ADLS Gen2, S3, GCS, S3-compatible; credentials from Vault or the environment | flags |
| snooketl | catalogs `rest`, `glue`, `hadoop` over the same stores; SQL sources over Postgres, MySQL, SQL Server, ClickHouse, Snowflake, Databricks SQL, Trino; a static Go binary with no runtime | `etl/connections.json`: catalogs and connections, credentials by environment variable |
| Raaga | master and agent over a Kafka or a Postgres bus (this machine uses Postgres); one agent per *environment*, a job's `target_environment_ref` picks the agent; Helm charts, per-cloud Terraform overlays, External Secrets; managed runtimes for AWS Lambda and Glue jobs, and Azure and GCP equivalents | `raaga/deploy/`; `register.py` |
| Custody, Keyring | Dockerfiles, Postgres primary and standby | compose here; managed Postgres there |

## Run 1 — ingestion here, bronze in the cloud

**What it is.** The four days and the stream again, from nothing, with every
contract's destination on a cloud catalog and bucket. The sources, Raaga,
Custody, Keyring and the snook binaries stay on this machine. The loader
pushes each run's file to the bucket and commits it through the cloud
catalog — that is the push; snook-ship is the alternative for the large
files if the direct path is slow on this uplink, and the contract's
`transfer:` block turns it on without touching anything else.

**Target: AWS first** — S3 and the Glue Data Catalog, because the loader
and snooketl both speak Glue natively and Run 2 then has nothing between
snooketl and the catalog. The others are one moving part more each:

| Target | Catalog | Store | Needs beyond credentials |
|---|---|---|---|
| **AWS** | Glue, `provider: glue` | S3 | a bucket, a Glue database, an IAM principal (below) |
| GCP / BigQuery | BigLake Metastore's Iceberg REST endpoint, `provider: rest`; the tables queried from BigQuery | GCS | a project, a bucket, a service-account key; policy tags carry the classification |
| Azure | an Iceberg REST catalog fronting ADLS (Polaris or Lakekeeper); `provider: polaris` | ADLS Gen2 | the REST catalog itself |
| Databricks | Unity Catalog, `provider: unity` | the workspace's external location | catalog, schema, external location; a token |

**What changes in the repo.**

1. `env.sh` gains a target profile: `SNOOK_TARGET=aws` selects
   `CATALOG_PROPS` and `SNOOK_S3_PROPS` for S3 and Glue from
   `.state/cloud.env` (git-ignored, mode 600); the default stays local.
2. The catalog is registered in the snook UI under a new name (`aws-glue`,
   provider glue, properties by reference), and every contract's
   destination is re-pointed at it and at `s3://<bucket>/landed/<table>` —
   edited in the UI as on day 4, the same journeys with a target switch.
3. snooketl's catalogs file gets a `glue` entry with the warehouse on the
   bucket; the silver and gold pipelines name it — one field each, in the
   editor. (In Run 1 snooketl still runs here, against the cloud catalog.)
4. Probes run against the cloud catalog; the Glue database and the bucket
   are listed by the AWS CLI into `evidence/cloud/`; the guide gains a
   section, the distribution guide a page.
5. Raaga is unchanged.

**Pre-checks**, a few minutes each with a definite answer: create a
partitioned table through Glue from a written file, evolve its schema, and
replace a partition — the three operations the days need; snooketl reading
one Glue table; the day-4 name-mapping and field-id checks on S3; a timing
of one profile snapshot's upload, since that paces the day.

**Credentials for Run 1 (AWS)**, in `.state/cloud.env`:

    AWS_REGION=…
    AWS_ACCESS_KEY_ID=…              # or AWS_PROFILE resolving to a role
    AWS_SECRET_ACCESS_KEY=…
    SNOOK_CLOUD_BUCKET=…             # a bucket for this demo alone
    SNOOK_GLUE_DATABASE=…            # e.g. snook_demo

The principal: on the bucket, `s3:ListBucket`, `s3:GetObject`,
`s3:PutObject`, `s3:DeleteObject`; on Glue, `glue:GetDatabase`,
`glue:CreateTable`, `glue:GetTable`, `glue:GetTables`, `glue:UpdateTable`,
`glue:DeleteTable`. A dedicated bucket and database keep the tear-down to
two deletions.

## Run 2 — silver and gold computed in the cloud

**What it is.** The bronze tables are in the cloud after Run 1. The SCD2
build, the three gold tables and the probes run *there*: snooketl on cloud
compute, reading bronze from the cloud catalog and whatever cloud sources
the pipelines need, writing silver and gold back to the same catalog. Raaga
dispatches them there: the ETL jobs move to a second environment whose
agent runs in the cloud, and the ingestion and estate jobs stay on this
machine's agent. The graph, the dependencies and the day's shape are
unchanged; the operator does what the operator does now.

**The compute.** Three options, in the order to prefer them:

1. **A Raaga agent on a cloud host** — an EC2 instance (or an ECS/EKS pod
   from the Helm chart) with the snook-etl binary on it, registered as
   environment `cloud-aws`. The agent runs snook-etl as a SHELL job the way
   this machine's agent does; the instance's IAM role is the credential for
   S3 and Glue, so no keys are on the host. This is the smallest change and
   the one that keeps Raaga's record identical: same job kinds, same
   outcomes, same inherited parameters.
2. **A container job per run** — the same agent submitting a snooketl
   container (Dockerfile to add: a scratch image with the static binary) as
   a Kubernetes pod (`LOCAL_POD` with an image) on EKS. Elastic, and the
   right shape once there are many pipelines; more to set up.
3. **A managed runtime** — Raaga's agent already drives AWS Lambda and Glue
   jobs (`REMOTE` execution). Glue jobs are Spark, not our binary; Lambda
   runs a container image but caps a run at 15 minutes and 10 GB, and the
   SCD2 build over ten million rows is near that ceiling. Not for this run.

**The bus.** Master and agent talk over a bus: Postgres here, Kafka in the
Helm deployment. A cloud agent must reach it. Two ways, and the second is
the better one:

- keep the master here and let the cloud agent reach this machine's
  Postgres bus over a tunnel — quick, fragile, fine for a first dispatch;
- **move the master and the bus to the cloud** (the Helm `master` and
  `postgres` charts, or a small RDS for the bus and the state store) and
  have *both* agents connect out to it: this machine's agent for
  ingestion and the estate, the cloud agent for ETL. Only outbound
  connections from here; the Raaga console moves with the master. This is
  Shape B's first step, taken because Run 2 needs it, and it is what the
  deploy directory was written for.

**Cloud sources for snooketl.** Bronze arrives through the catalog, so the
pipelines' Iceberg sources need only the catalog entry changed. Cloud
sources beyond the lake — a reference table in RDS, a Snowflake or
Databricks table, a Trino view — are `connections` in snooketl's file with
their DSNs by environment variable and the SQL drivers already compiled in;
a pipeline names the connection on a block, as the branch pipeline names
`branch_pg` today. On the cloud host those variables come from the secrets
store (External Secrets in the chart; SSM or Secrets Manager on a plain
instance), never from a file in the repo. The demo's own cloud source for
this run: the branch master moved to a small RDS Postgres, read by the
branch performance pipeline from the cloud — the same table, a different
address, to show that a cloud source is a connection like any other.

**What changes in the repo.**

1. A snooketl Dockerfile (option 2) or an install step for the host
   (option 1); a `cloud/` directory in the demo with the instance or chart
   values, the IAM role policy, and the agent's environment file template.
2. `register.py`: a second environment, `cloud-aws`; the four ETL jobs'
   `target_environment_ref` set to it; `run-job.sh etl` on the cloud host
   with the same arguments, reading the pipeline definitions from a copy
   of `etl/` the agent pulls from git (Raaga's repository root).
3. The Raaga master and bus in the cloud, both agents pointed at it; the
   console's address changes in `raaga/console.py` and `env.sh`.
4. Evidence: the runs page showing two environments, the cloud agent's
   logs, the same probes run from the cloud, Marquez receiving lineage from
   both sides (OpenLineage from snook-run here and snooketl there to the
   same collector, which then also moves to the cloud or is reached over
   the tunnel).

**Pre-checks**: the cloud agent registers and heartbeats against the cloud
master; a no-op SHELL job dispatched to `cloud-aws` returns an outcome; the
IAM role reads a bronze table through Glue from the host; one probe end to
end. Then the SCD2 build for day 1 as the first real job.

**Credentials for Run 2 (AWS)**, in addition to Run 1's:

- an IAM role for the cloud host (S3 and Glue as above, plus Secrets
  Manager or SSM read for the DSNs), or permission for me to create it
  from `cloud/iam-role.json`;
- an instance (or EKS access) to run the agent on, or permission to
  create one — a t3.xlarge is enough for the SCD2 build; the demo will say
  what it cost;
- an RDS Postgres for the Raaga bus and state, or permission to create a
  small one; and one for the branch master if the cloud source is to be
  shown;
- a security-group or private-link arrangement so that this machine's
  agent reaches the bus outbound and the console is reachable.

## Sequence

1. Run 1 pre-checks; Run 1 from nothing against S3 and Glue; the guide and
   the PDF updated.
2. Raaga master and bus to the cloud; this machine's agent re-pointed;
   the four days' ingestion still runs from here to prove nothing changed.
3. The cloud agent and environment; the four ETL jobs moved; Run 2 from
   the day-1 SCD2 build; the guide and the PDF updated.

## Said now

- Glue is the least exercised catalog in these tools; the pre-checks find
  out early and Polaris-on-S3 is the fallback that keeps the day's shape.
- Upload time paces Run 1; the compute paces nothing.
- Custody and Keyring stay on this machine in both runs. A cloud reader,
  and the cloud compute, see ciphertext, tokens, pseudonyms and masks, and
  join on them. The stream's pseudonymised email joins the profile's
  pseudonymised email in the cloud without either being readable there;
  that is worth a paragraph in the guide.
- Moving the master is the one step that changes an operator's habits:
  the console's address. Everything else looks the same from the chair.
