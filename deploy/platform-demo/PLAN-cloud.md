# The next runs: bronze pushed to the cloud, silver and gold computed there — on AWS, on EKS

Two runs, in order. The first moves the lake: ingestion stays on this
machine and lands bronze on S3 under the Glue Data Catalog. The second
moves the compute for silver and gold: snooketl runs as pods on EKS,
reading the bronze that is already there and the cloud sources it needs,
and Raaga dispatches it there the way it dispatches to this machine now —
Raaga's own charts and its EKS overlay are how it gets there. No Spark
anywhere: snook-etl is a static binary, a container of it is the job, and
a pod runs it. Nothing about the contracts, the pipelines or the graph
changes shape; what changes is where a destination lives and which agent
a job lands on.

## What the tools already do on AWS

| Tool | Reach | Told how |
|---|---|---|
| snook-load | writes to S3 (iceberg-go FileIO, `s3.*` properties or the SDK's default credential chain, so an IAM role works with no keys); commits through Glue with `provider: glue`; Glue column parameters carry the classification | `destination.catalog` and `landed_prefix` in the contract; properties by reference |
| snook-ship | S3 with an access key or an IAM role | the contract's `transfer:` block, if the direct push is slow on this uplink |
| snooketl | Glue as a catalog it reads and writes, over S3; SQL sources over Postgres (RDS), SQL Server, Snowflake, Databricks SQL, Trino, ClickHouse; a static Go binary, so a scratch container image | `etl/connections.json`; credentials by environment variable |
| Raaga | Helm charts for master and agent; the EKS overlay: ECR images, IRSA for the control pods, RDS for PostgreSQL, Secrets Manager through External Secrets, and *Kubernetes runtime pods with their own IRSA role* for the jobs; one agent per environment, a job's `target_environment_ref` picks it; Lambda and Glue jobs as managed runtimes, which this run does not need | `raaga/deploy/overlays/eks`; `register.py` |
| Custody, Keyring | Dockerfiles, Postgres primary and standby | stay on this machine in both runs |

Nothing to bring: Glue is the catalog, S3 the store, and both tools speak
to them natively. (If a Databricks workspace is in the picture, Unity
Catalog is the alternative with `provider: unity`; not needed here.)

## Run 1 — ingestion here, bronze on S3 under Glue

**What it is.** The four days and the stream again, from nothing, with
every contract's destination on Glue and the bucket. The sources, Raaga,
Custody, Keyring and the snook binaries stay on this machine. The loader
pushes each run's file to the bucket and commits it through Glue — that is
the push. Only protected data leaves the machine; tokens and keys do not,
which is the argument for protecting it on the way in.

**Before Run 1, on AWS**: a bucket for this demo alone and a Glue database
(`snook_demo`); an IAM principal for this machine with read, write and
delete on the bucket and get-database plus create, get, update and delete
table on the database. Two things, so the tear-down is two deletions.

**What changes in the repo.**

1. `env.sh` gains a target profile: `SNOOK_TARGET=aws` selects
   `CATALOG_PROPS` (Glue, region) and the store properties from
   `.state/cloud.env`, git-ignored, mode 600; the default stays local.
2. The catalog is registered in the snook UI under a new name (`aws-glue`,
   provider glue, properties by reference), and every contract's
   destination is re-pointed at it and at `s3://<bucket>/landed/<table>` —
   edited in the UI as on day 4, the same journeys with a target switch.
3. snooketl's catalogs file gets a `glue` entry, `access: readwrite`, with
   the warehouse on the bucket; the silver and gold pipelines name it —
   one field each, in the editor. In Run 1 snooketl still runs here.
4. Probes against Glue; the bucket and the database listed by the AWS CLI
   into `evidence/cloud/`; the guide gains a section, the distribution
   guide a page.
5. Raaga is unchanged.

**Pre-checks**, a few minutes each with a definite answer: create a
partitioned table through Glue from a written file on S3, evolve its
schema, replace a partition — the three operations the days need; snooketl
reading one Glue table and writing one; the day-4 name-mapping and
field-id checks on S3; the upload time of one profile snapshot, which paces
the day. Glue is the least exercised catalog in these tools; if a commit
shape it does not accept turns up, that is a finding, and Polaris on S3 is
the fallback that keeps the day's shape.

**Credentials for Run 1**, in `.state/cloud.env`:

    AWS_REGION=…
    AWS_ACCESS_KEY_ID=…              # or AWS_PROFILE resolving to a role
    AWS_SECRET_ACCESS_KEY=…
    SNOOK_CLOUD_BUCKET=…
    SNOOK_GLUE_DATABASE=snook_demo

If I am to create the bucket and database rather than receive them, the
principal also needs `s3:CreateBucket` and `glue:CreateDatabase` — or a
resource group I own outright.

## Run 2 — silver and gold computed on EKS

**What it is.** Bronze is on S3 under Glue after Run 1. The SCD2 build,
the three gold tables and the probes run on EKS: snooketl as a container,
reading bronze through Glue and the cloud sources the pipelines need,
writing silver and gold back through Glue. Raaga dispatches them there:
the four ETL jobs move to a second environment, `aws-eks`, whose agent runs
on the cluster; the ingestion and estate jobs stay on this machine's agent.
The graph, the dependencies, the inherited business day and the operator's
day are unchanged.

**How a job runs on EKS.** Raaga's agent chart already runs jobs as
Kubernetes pods with their own IRSA role — the `LOCAL_POD` execution mode
with an image. The image is snooketl: a Dockerfile to add, a scratch base
and the static binary, pushed to ECR. Each ETL run is one pod: it pulls
the pipeline definition (Raaga's repository root, the demo's `etl/`), runs
`snook-etl run` with the inherited `business_date`, pushes metrics and
lineage, exits. The pod's role has S3 on the bucket and Glue on the
database; no key is on any host. Ten million rows of SCD2 took 140 s and a
few GB here; a node group with 8 GB for the runtime pods is enough, and
the demo will record what it used.

**The bus.** Master and agent talk over a bus: Postgres here, Kafka in the
chart. The clean topology is the master and the bus on EKS from the
overlay — RDS for PostgreSQL for state, the Kafka chart (or MSK, or the
Postgres bus on the same RDS) for transport — with *both* agents connecting
outbound to it: this machine's for ingestion and the estate, the cluster's
for ETL. Only outbound connections from here; the Raaga console moves with
the master. The quick alternative, the cluster agent reaching this
machine's Postgres bus over a tunnel, works for a first dispatch and is
not the shape to keep.

**Cloud sources for snooketl.** Bronze arrives through the catalog, so the
Iceberg sources need only the catalog entry. Cloud sources beyond the lake
are `connections` in snooketl's file with their DSNs by environment
variable, and the drivers are compiled in; a pipeline names the connection
on a block, as the branch pipeline names `branch_pg` today. On EKS the
variables come from Secrets Manager through External Secrets. The demo's
own cloud source: the branch master moved to a small RDS Postgres, read by
the branch performance pipeline from the cluster — the same table, a
different address, to show that a cloud source is a connection like any
other. A Redshift (Postgres driver), Snowflake or Databricks SQL source
would be wired the same way if any is in the picture.

**What changes in the repo.**

1. `snooketl/Dockerfile` and a build-and-push step to ECR; a `cloud/`
   directory in the demo holding the overlay values used, the IAM policies
   (this machine's principal, the runtime role, the agent role), the IRSA
   trust subjects, and the agent's environment template.
2. `register.py`: a second environment, `aws-eks`; the four ETL jobs'
   `target_environment_ref` set to it with the snooketl image; `run-job.sh
   etl` unchanged in what it says, running inside the pod.
3. The Raaga master and bus on EKS, both agents pointed at it; the
   console's address in `raaga/console.py` and `env.sh`.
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
names; an RDS for PostgreSQL for Raaga (and one for the branch master if
the cloud source is to be shown); a Secrets Manager namespace the External
Secrets operator can read; a security group that lets this machine's agent
reach the bus outbound and the console be reached.

## Sequence

1. The bucket and the Glue database; Run 1 pre-checks; Run 1 from
   nothing; the guide and the PDF updated.
2. EKS, ECR, RDS, Secrets Manager; Raaga master and bus on EKS from the
   overlay; this machine's agent re-pointed; one day's ingestion run from
   here to prove nothing changed.
3. The snooketl image, the cluster agent and the `aws-eks` environment;
   the four ETL jobs moved; Run 2 from the day-1 SCD2 build; the guide and
   the PDF updated.

## If not AWS

The same two runs on Azure (ADLS Gen2 with Apache Polaris on AKS as the
catalog the platform brings, since Azure has no native Iceberg catalog;
the `aks` overlay) or GCP (GCS and BigLake's Iceberg REST endpoint,
queried from BigQuery; the `gke` overlay). The shape does not change; the
catalog and the overlay do.

## Said now

- Glue is the least exercised catalog here; the pre-checks find out early
  and Polaris on S3 is the fallback.
- Upload time paces Run 1; nothing paces Run 2 but the SCD2 build.
- Custody and Keyring stay here in both runs. The cluster, and any reader
  in AWS, see ciphertext, tokens, pseudonyms and masks, and join on them:
  the stream's pseudonymised email joins the profile's without either
  being readable there. That is a paragraph for the guide.
- Moving the master is the one step that changes an operator's habits: the
  console's address. Everything else looks the same from the chair.
