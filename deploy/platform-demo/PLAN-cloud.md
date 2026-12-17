# The next runs: bronze pushed to the cloud, silver and gold computed there — on AWS, on EKS

Two runs, in order. The first moves the lake: ingestion stays on this
machine and lands bronze on S3 under the Glue Data Catalog. The second
moves the compute for silver and gold: artio-etl runs as pods on EKS,
reading the bronze that is already there and the cloud sources it needs,
and Artio Orchestra dispatches it there the way it dispatches to this machine now —
Artio Orchestra's own charts and its EKS overlay are how it gets there. No Spark
anywhere: artio-etl is a static binary, a container of it is the job, and
a pod runs it. Nothing about the contracts, the pipelines or the graph
changes shape; what changes is where a destination lives and which agent
a job lands on.

## What the tools already do on AWS

| Tool | Reach | Told how |
|---|---|---|
| artio-load | writes to S3 (iceberg-go FileIO, `s3.*` properties or the SDK's default credential chain, so an IAM role works with no keys); commits through Glue with `provider: glue`; Glue column parameters carry the classification | `destination.catalog` and `landed_prefix` in the contract; properties by reference |
| artio-ship | S3 with an access key or an IAM role | the contract's `transfer:` block, if the direct push is slow on this uplink |
| artio-etl | Glue as a catalog it reads and writes, over S3; SQL sources over Postgres (RDS), SQL Server, Snowflake, Databricks SQL, Trino, ClickHouse; a static Go binary, so a scratch container image | `etl/connections.json`; credentials by environment variable |
| Artio Orchestra | Helm charts for master and agent; the EKS overlay: ECR images, IRSA for the control pods, RDS for PostgreSQL, Secrets Manager through External Secrets, and *Kubernetes runtime pods with their own IRSA role* for the jobs; one agent per environment, a job's `target_environment_ref` picks it; Lambda and Glue jobs as managed runtimes, which this run does not need | `artio-orchestra/deploy/overlays/eks`; `register.py` |
| Artio Custody, Artio Keyring | Dockerfiles, Postgres primary and standby | stay on this machine in both runs |

Nothing to bring: Glue is the catalog, S3 the store, and both tools speak
to them natively. (If a Databricks workspace is in the picture, Unity
Catalog is the alternative with `provider: unity`; not needed here.)

## Run 1 — ingestion here, bronze on S3 under Glue

**What it is.** The four days and the stream again, from nothing, with
every contract's destination on Glue and the bucket. The sources, Artio Orchestra,
Artio Custody, Artio Keyring and the Artio Ingest binaries stay on this machine. The loader
pushes each run's file to the bucket and commits it through Glue — that is
the push. Only protected data leaves the machine; tokens and keys do not,
which is the argument for protecting it on the way in.

**Before Run 1, on AWS**: a bucket for this demo alone and a Glue database
(`artio_demo`); an IAM principal for this machine with read, write and
delete on the bucket and get-database plus create, get, update and delete
table on the database. Two things, so the tear-down is two deletions.

**What changes in the repo.**

1. `env.sh` gains a target profile: `ARTIO_TARGET=aws` selects
   `CATALOG_PROPS` (Glue, region) and the store properties from
   `.state/cloud.env`, git-ignored, mode 600; the default stays local.
2. The catalog is registered in the Artio Ingest UI under a new name (`aws-glue`,
   provider glue, properties by reference), and every contract's
   destination is re-pointed at it and at `s3://<bucket>/landed/<table>` —
   edited in the UI as on day 4, the same journeys with a target switch.
3. artio-etl's catalogs file gets a `glue` entry, `access: readwrite`, with
   the warehouse on the bucket; the silver and gold pipelines name it —
   one field each, in the editor. In Run 1 artio-etl still runs here.
4. Probes against Glue; the bucket and the database listed by the AWS CLI
   into `evidence/cloud/`; the guide gains a section, the distribution
   guide a page.
5. Artio Orchestra is unchanged.

**Pre-checks**, a few minutes each with a definite answer: create a
partitioned table through Glue from a written file on S3, evolve its
schema, replace a partition — the three operations the days need; artio-etl
reading one Glue table and writing one; the day-4 name-mapping and
field-id checks on S3; the upload time of one profile snapshot, which paces
the day. Glue is the least exercised catalog in these tools; if a commit
shape it does not accept turns up, that is a finding, and Polaris on S3 is
the fallback that keeps the day's shape.

**Credentials for Run 1**, in `.state/cloud.env`:

    AWS_REGION=…
    AWS_ACCESS_KEY_ID=…              # or AWS_PROFILE resolving to a role
    AWS_SECRET_ACCESS_KEY=…
    ARTIO_CLOUD_BUCKET=…
    ARTIO_GLUE_DATABASE=artio_demo

If I am to create the bucket and database rather than receive them, the
principal also needs `s3:CreateBucket` and `glue:CreateDatabase` — or a
resource group I own outright.

## Run 2 — silver and gold computed on EKS

**What it is.** Bronze is on S3 under Glue after Run 1. The SCD2 build,
the three gold tables and the probes run on EKS: artio-etl as a container,
reading bronze through Glue and the cloud sources the pipelines need,
writing silver and gold back through Glue. Artio Orchestra dispatches them there:
the four ETL jobs move to a second environment, `aws-eks`, whose agent runs
on the cluster; the ingestion and estate jobs stay on this machine's agent.
The graph, the dependencies, the inherited business day and the operator's
day are unchanged.

**How a job runs on EKS.** Artio Orchestra's agent chart already runs jobs as
Kubernetes pods with their own IRSA role — the `LOCAL_POD` execution mode
with an image. The image is artio-etl: a Dockerfile to add, a scratch base
and the static binary, pushed to ECR. Each ETL run is one pod: it pulls
the pipeline definition (Artio Orchestra's repository root, the demo's `etl/`), runs
`artio-etl run` with the inherited `business_date`, pushes metrics and
lineage, exits. The pod's role has S3 on the bucket and Glue on the
database; no key is on any host. Ten million rows of SCD2 took 140 s and a
few GB here; a node group with 8 GB for the runtime pods is enough, and
the demo will record what it used.

**The bus.** Master and agent talk over a bus: Postgres here, Kafka in the
chart. The clean topology is the master and the bus on EKS from the
overlay — RDS for PostgreSQL for state, the Kafka chart (or MSK, or the
Postgres bus on the same RDS) for transport — with *both* agents connecting
outbound to it: this machine's for ingestion and the estate, the cluster's
for ETL. Only outbound connections from here; the Artio Orchestra console moves with
the master. The quick alternative, the cluster agent reaching this
machine's Postgres bus over a tunnel, works for a first dispatch and is
not the shape to keep.

**Cloud sources for artio-etl.** Bronze arrives through the catalog, so the
Iceberg sources need only the catalog entry. Cloud sources beyond the lake
are `connections` in artio-etl's file with their DSNs by environment
variable, and the drivers are compiled in; a pipeline names the connection
on a block, as the branch pipeline names `branch_pg` today. On EKS the
variables come from Secrets Manager through External Secrets. The demo's
own cloud source: the branch master moved to a small RDS Postgres, read by
the branch performance pipeline from the cluster — the same table, a
different address, to show that a cloud source is a connection like any
other. A Redshift (Postgres driver), Snowflake or Databricks SQL source
would be wired the same way if any is in the picture.

**What changes in the repo.**

1. `artio-etl/Dockerfile` and a build-and-push step to ECR; a `cloud/`
   directory in the demo holding the overlay values used, the IAM policies
   (this machine's principal, the runtime role, the agent role), the IRSA
   trust subjects, and the agent's environment template.
2. `register.py`: a second environment, `aws-eks`; the four ETL jobs'
   `target_environment_ref` set to it with the artio-etl image; `run-job.sh
   etl` unchanged in what it says, running inside the pod.
3. The Artio Orchestra master and bus on EKS, both agents pointed at it; the
   console's address in `artio-orchestra/console.py` and `env.sh`.
4. Evidence: the runs page showing two environments; a runtime pod's log;
   the same probes run from the cluster; Marquez receiving lineage from
   both sides (the collector moves to EKS with the master, or is reached
   from here outbound).

**Pre-checks**: the cluster agent registers and heartbeats against the
master; a no-op job dispatched to `aws-eks` comes back as a pod's outcome;
the runtime role reads a bronze table through Glue; one probe end to end.
Then the SCD2 build for day 1 as the first real job.

**Credentials and access for Run 2**, beyond Run 1: an EKS cluster with
an OIDC provider, the EBS CSI driver and a `gp3` storage class (or
permission to create one — `eksctl` does all three); ECR push; the IRSA
roles for master, agent, runtime and External Secrets, created by me from
`cloud/` if the account allows or by you from the subjects the overlay
names; an RDS for PostgreSQL for Artio Orchestra (and one for the branch master if
the cloud source is to be shown); a Secrets Manager namespace the External
Secrets operator can read; a security group that lets this machine's agent
reach the bus outbound and the console be reached.

## Credentials in a local HashiCorp Vault

Yes, and most of the platform already reads from one. What exists:

- `artio-secrets` resolves `vault:<mount>/data/<path>#<key>` from KV v2,
  logging in with a token, an AppRole, or Kubernetes auth, and is
  rotation-aware (the current and the previous version of a secret).
  artio-run uses it for a contract's `dsn_ref`, the catalog's `props_ref`
  and a transfer's `auth_ref`; the authoring API persists those references
  and never a value.
- artio-ship logs in to Vault itself (AppRole, token or Kubernetes) and
  reads its cloud credentials from KV v2.
- Artio Orchestra's agent hands a job a wrapped Vault credential
  (`runtime_identity_ref: vault-wrap:…`) as a file that exists for the run.
- `deploy/vault/` is a local Vault in Docker with an AppRole that can read
  `secret/artio/*` and nothing else, its ids written to `.state/` (mode
  600) and never printed, and `verify.sh` proving the resolver, the refusal
  outside the policy and the rotation case against it.

What is not there yet: artio-etl reads its DSNs and catalog properties from
environment variables only. One small change — a `dsn_ref` and a
`properties_ref` on its connections and catalogs, resolved through
`artio-secrets`, which is a Go module it can import — and it reads the
same references the contracts do. On EKS the pods can instead take them
from Vault through the External Secrets operator, which speaks to Vault
as it does to Secrets Manager.

**How the demo will use it.**

1. Vault joins the estate's constant plane (phase 1), from `deploy/vault`
   but with file storage rather than dev mode, so what is stored survives a
   restart; the unseal key and the root token live in `.state/`, mode 600.
   A policy `artio-demo` reads `secret/artio/*`; one AppRole for artio-run
   and the API, one for artio-ship, one for artio-etl.
2. Every secret the demo has today moves in: the KYC and branch DSNs, the
   lake's catalog properties, Artio Keyring's restricted capability, Artio Custody's
   principals; then the cloud credentials, one secret per target —
   `secret/artio/cloud/aws`, `gcp`, `azure`, `snowflake`, `databricks` —
   each with the keys the plan lists. You put them in yourself with
   `vault kv put` (a `deploy/vault/put.sh` reads from a prompt and echoes
   nothing), so no value passes through this chat, a file in the repo, or
   a shell history.
3. The contracts point at references, edited in the Artio Ingest UI: `dsn_ref:
   vault:secret/data/artio/kyc#dsn`, `props_ref:
   vault:secret/data/artio/lake#props`, and for the cloud targets the
   catalog's properties and the transfer's `auth_ref` the same way. The
   only environment the run needs is `VAULT_ADDR` and the AppRole ids,
   sourced by `env.sh` from `.state/approle.env`.
4. On EKS, Vault is reached as the pods' Kubernetes auth role from a Vault
   there — Vault's own Helm chart on the cluster, or HCP Vault — with the
   same paths; the local Vault stays the operator's, and the two are not
   the same instance, because a machine here must never be what a cluster
   there depends on.

**Evidence** for the guide: the contract carrying references and no
values; `verify.sh` against the demo's Vault; a run's log showing the
resolver's login and nothing else; a 403 when the AppRole reads outside its
policy; the rotation case — a DSN's password changed in Vault, the next run
using it, nothing edited.

## Sequence, as decided

1. **Before any credential arrives** — the work that does not wait
   (done, on this machine, 2026-09-04; see the guide's section 5d):
   `destination.catalogs_also` in artio-load, proven here against MinIO
   and a second local REST catalog; artio-etl's Dockerfile and its
   `dsn_ref` / `properties_ref` through artio-secrets; Vault into the
   estate's constant plane and every existing secret moved in; the target
   profiles in `env.sh`; the `cloud/` directory with the EKS and GKE
   overlay values, the IAM and IRSA policies, the GKE workload-identity
   bindings; the second and third Artio Orchestra environments in `register.py`;
   the credential-reference field in the Artio Ingest UI's connection form.
2. **Ingestion to every cloud at once.** Run 1 from nothing (AWS alone,
   2026-09-05 01:00Z to 03:03Z: four days and the stream on S3 under
   Glue, every gold value the local pass's — the guide's section 5e; GCP
   and Azure join as their secrets arrive): the primary on
   S3 under Glue, mirrors on GCS and ADLS, the same commit into BigLake and
   Polaris, Snowflake and Databricks registered over the S3 copy. Every
   day's bronze partition counted from Athena, BigQuery, Polaris, Snowflake
   and Databricks SQL — five readers, one number, one manifest with three
   copies under one digest.
3. **ETL on EKS.** Run 2 (images pushed, the bus and the charts' values
   applied, this machine's cloud mode written; waiting on the cluster's
   first nodegroup to bring up nodes, 2026-09-05 04:15Z): the Artio Orchestra master and bus on EKS, this machine's
   agent re-pointed, the four ETL jobs in the `aws-eks` environment as
   artio-etl pods reading Glue and writing silver and gold to it; the branch
   master on RDS as the cloud source.
4. **The same ETL on GKE, against GCP.** The pipelines re-pointed at the
   BigLake catalog and the cloud source at its GCP counterpart (Cloud SQL
   for the branch master), the jobs in a `gcp-gke` environment from the
   `gke` overlay, the same image from Artifact Registry. The evidence that
   carries the argument: `git diff` of each pipeline between the two runs
   is the catalog name and the connection name and nothing else; the gold
   tables agree row for row across the two clouds; the Artio Orchestra runs page
   shows the same graph in two environments.

That is the platform-agnostic claim made as a record rather than a slide:
the same contracts landed on five targets in one run, the same pipelines
computed on two clouds with a two-line diff, and a CDO who can move the
compute or the lake between clouds without touching the logic has
something to negotiate with.

## If only one

The same two runs on Azure (ADLS Gen2 with Apache Polaris on AKS as the
catalog the platform brings, since Azure has no native Iceberg catalog;
the `aks` overlay) or GCP (GCS and BigLake's Iceberg REST endpoint,
queried from BigQuery; the `gke` overlay). The shape does not change; the
catalog and the overlay do.

## Said now

- Glue is the least exercised catalog here; the pre-checks find out early
  and Polaris on S3 is the fallback.
- Upload time paces Run 1; nothing paces Run 2 but the SCD2 build.
- Artio Custody and Artio Keyring stay here in both runs. The cluster, and any reader
  in AWS, see ciphertext, tokens, pseudonyms and masks, and join on them:
  the stream's pseudonymised email joins the profile's without either
  being readable there. That is a paragraph for the guide.
- Moving the master is the one step that changes an operator's habits: the
  console's address. Everything else looks the same from the chair.

## Status, 2026-09-05 evening
- Run 1 (four days from this machine to S3 under Glue): done, guide 5e.
- Run 2 (day 5 under the master on EKS, the ETL in the pod): done, guide 5f; findings 34–45, the history merge now streams.
- GCP set up: BigLake as a provider in every tool, pre-checks passed (`evidence/cloud/gcp-prechecks.txt`), findings 46–47.
- Run 3 (day 6 to both clouds at once, ETL on EKS): done, guide 5g; findings 48–49.
- Run 4 (day 6's ETL on GKE against BigLake, the same pipelines with the catalog's name changed, a third agent under the same master): done, guide 5h; the gold identical to the cent; findings 50–53.
- Artio DR, the asynchronous shape: `artio-drd iceberg` replicated the eight tables, 34 GB, every snapshot, from Glue over S3 to BigLake over GCS — 35 minutes from this machine, 10 minutes 35 seconds from a Job on GKE beside the target; every replica probe equals Glue's (guide 5i; findings 54–55).
- The final shape (guide 5j): raw ingested to both clouds by the load, silver and gold built once a day in the primary cloud and the day's delta replicated the other way — day 7 under AWS (forward delta 41 MB in 27 s from the GKE Job), day 8 under GCP (the SCD2 on GKE continuing the replicated lineage; reverse delta 41 MB in 14 s from a Job on EKS), day 9 under AWS again (forward delta once more). `ARTIO_ORCHESTRA_ETL_PRIMARY` chooses the cloud; the replicator runs both ways (`cloud/artio/{gke,eks}`). Findings 56–66; the scheduler fix of 64 is in Artio Orchestra's master.
- The third cloud (guide 5k): Azure joined as ADLS Gen2 with Apache Polaris on AKS as the catalog the platform brings, a third Artio Orchestra environment `azure-aks`, and a third mirror and catalog on every contract. Day 10 landed every ingestion in S3+Glue, GCS+BigLake and ADLS+Polaris with the ETL on EKS; day 11 ran the ETL on AKS on the replicated silver and gold and sent its delta back to Glue (8 s) and on to BigLake (19 s). Findings 67–71; the agent's Postgres store fix is in Artio Orchestra.
- Next: Databricks (Unity Catalog through its Iceberg REST endpoint, the Delta hop where a table is managed) and Microsoft Fabric as a reader over the ADLS tables; Snowflake over each cloud's own catalog (`cloud/snowflake/`, not yet run; Snowflake read the tables directly in August's cloud tests, `docs/history/2026-08-cloud-test-plan.md`); the replicator's continuous mode exercised by a day landing after the replica exists.
