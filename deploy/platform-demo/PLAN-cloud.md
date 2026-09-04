# The next runs: bronze pushed to the cloud, silver and gold computed there — on Azure, on AKS

Two runs, in order. The first moves the lake: ingestion stays on this
machine and lands bronze on ADLS Gen2 under an Iceberg catalog the
platform owns. The second moves the compute for silver and gold: snooketl
runs on AKS, reading the bronze that is already there and the cloud
sources it needs, and Raaga dispatches it there the way it dispatches to
this machine now — Raaga's own charts and its AKS overlay are how it gets
there. No Spark anywhere: snook-etl is a static binary, and a container of
it is the job. Nothing about the contracts, the pipelines or the graph
changes shape; what changes is where a destination lives and which agent a
job lands on.

## What the tools already do on Azure

| Tool | Reach | Told how |
|---|---|---|
| snook-load | writes to ADLS Gen2 (iceberg-go FileIO: `adls.sas-token.<account>`, `adls.connection-string.<account>`, or shared key); commits through any Iceberg REST catalog, with `provider: polaris` for Apache Polaris and `unity` for Databricks | `destination.catalog` and `landed_prefix` in the contract; properties by reference |
| snook-ship | ADLS Gen2 with a SAS or a service principal, azcopy or the native SDK | the contract's `transfer:` block, if the direct push is slow on this uplink |
| snooketl | reads and writes through a REST catalog it is told is writable; SQL sources over Postgres (Azure Database for PostgreSQL), SQL Server, Databricks SQL, Snowflake, Trino; a static Go binary, so a scratch container image | `etl/connections.json`; credentials by environment variable |
| Raaga | Helm charts for master and agent; the AKS overlay: ACR images, Azure Workload Identity for the control pods, Azure Database for PostgreSQL, Key Vault through External Secrets, and *Kubernetes runtime pods with their own managed identity* for the jobs; one agent per environment, a job's `target_environment_ref` picks it; Azure Functions as a managed runtime, which this run does not need | `raaga/deploy/overlays/aks`; `register.py` |
| Custody, Keyring | Dockerfiles, Postgres primary and standby | stay on this machine in both runs |

The one thing Azure does not have that AWS does is a native Iceberg
catalog. The platform brings its own: **Apache Polaris on AKS**, with Azure
Database for PostgreSQL as its metastore and the ADLS container as its
warehouse. The loader has a provider for it, snooketl reads and writes it
as a REST catalog it owns, and it is the same catalog for Run 1 and Run 2.
(Unity Catalog on Azure Databricks is the alternative if a Databricks
workspace is already in the picture; Fabric/OneLake is not a writable
Iceberg catalog for an outside loader and is out.)

## Run 1 — ingestion here, bronze on ADLS

**What it is.** The four days and the stream again, from nothing, with
every contract's destination on Polaris and the ADLS container. The
sources, Raaga, Custody, Keyring and the snook binaries stay on this
machine. The loader pushes each run's file to the container and commits it
through Polaris — that is the push. Only protected data leaves the
machine; tokens and keys do not, which is the argument for protecting it
on the way in.

**Before Run 1, on Azure**: a resource group; a storage account with the
hierarchical namespace on and one container; a small AKS cluster (two
nodes are enough for Polaris now and the agent later); ACR; an Azure
Database for PostgreSQL flexible server (Polaris's metastore now, Raaga's
state and bus later); Key Vault. Polaris deployed on AKS from its chart,
one catalog pointing at the container, a principal for this machine and
one for the AKS runtime identity.

**What changes in the repo.**

1. `env.sh` gains a target profile: `SNOOK_TARGET=azure` selects
   `CATALOG_PROPS` (Polaris URI and credential) and the store properties
   (`adls.sas-token.<account>` or the connection string) from
   `.state/cloud.env`, git-ignored, mode 600; the default stays local.
2. The catalog is registered in the snook UI under a new name
   (`azure-polaris`, provider polaris, properties by reference), and every
   contract's destination is re-pointed at it and at
   `abfss://<container>@<account>.dfs.core.windows.net/landed/<table>` —
   edited in the UI as on day 4, the same journeys with a target switch.
3. snooketl's catalogs file gets the Polaris entry, `access: readwrite`,
   with the warehouse on the container; the silver and gold pipelines name
   it — one field each, in the editor. In Run 1 snooketl still runs here.
4. Probes against Polaris; the container listed by the Azure CLI and the
   catalog by its API into `evidence/cloud/`; the guide gains a section,
   the distribution guide a page.
5. Raaga is unchanged.

**Pre-checks**, a few minutes each with a definite answer: create a
partitioned table through Polaris from a written file on ADLS, evolve its
schema, replace a partition — the three operations the days need; snooketl
reading one table and writing one; the day-4 name-mapping and field-id
checks on ADLS; the upload time of one profile snapshot, which paces the
day.

**Credentials for Run 1**, in `.state/cloud.env`:

    AZURE_TENANT_ID=…                 AZURE_SUBSCRIPTION_ID=…
    AZURE_CLIENT_ID=…                 AZURE_CLIENT_SECRET=…        # a service principal for this machine
    SNOOK_ADLS_ACCOUNT=…              SNOOK_ADLS_CONTAINER=…
    SNOOK_ADLS_SAS=…                  # or the connection string; the loader takes either
    SNOOK_POLARIS_URI=…               SNOOK_POLARIS_CREDENTIAL=…   # client id:secret of the Polaris principal

The service principal needs *Storage Blob Data Contributor* on the
container and nothing else on the subscription; if I am to create the
Azure resources rather than receive them, *Contributor* on one resource
group made for this demo, so the tear-down is the deletion of that group.

## Run 2 — silver and gold computed on AKS

**What it is.** Bronze is on ADLS under Polaris after Run 1. The SCD2
build, the three gold tables and the probes run on AKS: snooketl as a
container, reading bronze through Polaris and the cloud sources the
pipelines need, writing silver and gold back through Polaris. Raaga
dispatches them there: the four ETL jobs move to a second environment,
`azure-aks`, whose agent runs on the cluster; the ingestion and estate
jobs stay on this machine's agent. The graph, the dependencies, the
inherited business day and the operator's day are unchanged.

**How a job runs on AKS.** Raaga's agent chart already runs jobs as
Kubernetes pods with their own managed identity — the `LOCAL_POD`
execution mode with an image. The image is snooketl: a Dockerfile to add,
a scratch base and the static binary, pushed to ACR. Each ETL run is one
pod: it pulls the pipeline definition (Raaga's repository root, the demo's
`etl/`), runs `snook-etl run` with the inherited `business_date`, pushes
metrics and lineage, exits. The pod's workload identity has *Storage Blob
Data Contributor* on the container and the Polaris principal's credential
from Key Vault; no key is on any host. Ten million rows of SCD2 took 140 s
and a few GB here; a node with 8 GB for the runtime pods is enough, and the
demo will record what it used.

**The bus.** Master and agent talk over a bus: Postgres here, Kafka in the
chart. The clean topology is the master and the bus on AKS from the
overlay — Azure Database for PostgreSQL for state, the Kafka chart or the
Postgres bus for transport — with *both* agents connecting outbound to it:
this machine's for ingestion and the estate, the cluster's for ETL. Only
outbound connections from here; the Raaga console moves with the master.
The quick alternative, the cluster agent reaching this machine's Postgres
bus over a tunnel, works for a first dispatch and is not the shape to keep.

**Cloud sources for snooketl.** Bronze arrives through the catalog, so the
Iceberg sources need only the catalog entry. Cloud sources beyond the lake
are `connections` in snooketl's file with their DSNs by environment
variable, and the drivers are compiled in; a pipeline names the connection
on a block, as the branch pipeline names `branch_pg` today. On AKS the
variables come from Key Vault through External Secrets. The demo's own
cloud source: the branch master moved to Azure Database for PostgreSQL,
read by the branch performance pipeline from the cluster — the same table,
a different address, to show that a cloud source is a connection like any
other. A Databricks SQL warehouse or Synapse serverless (SQL Server
driver) would be wired the same way if either is in the picture.

**What changes in the repo.**

1. `snooketl/Dockerfile` and a build-and-push step to ACR; a `cloud/`
   directory in the demo holding the overlay values used, the Polaris
   chart values, the workload-identity federations, and the agent's
   environment template.
2. `register.py`: a second environment, `azure-aks`; the four ETL jobs'
   `target_environment_ref` set to it with the snooketl image; `run-job.sh
   etl` unchanged in what it says, running inside the pod.
3. The Raaga master and bus on AKS, both agents pointed at it; the
   console's address in `raaga/console.py` and `env.sh`.
4. Evidence: the runs page showing two environments; a runtime pod's log;
   the same probes run from the cluster; Marquez receiving lineage from
   both sides (the collector moves to AKS with the master, or is reached
   from here outbound).

**Pre-checks**: the cluster agent registers and heartbeats against the
master; a no-op job dispatched to `azure-aks` comes back as a pod's
outcome; the runtime identity reads a bronze table through Polaris; one
probe end to end. Then the SCD2 build for day 1 as the first real job.

**Credentials and access for Run 2**, beyond Run 1: `AcrPush` for the
image; AKS cluster access (kubeconfig, or *Azure Kubernetes Service RBAC
Cluster Admin* on the demo cluster); federated identity credentials for the
master, agent, runtime and Key Vault service accounts — created by me if
the resource group is mine, else by you from the subjects the overlay
names; Azure Database for PostgreSQL for Raaga (and for the branch master
if the cloud source is to be shown); a Key Vault the External Secrets
operator can read.

## Sequence

1. Azure resources (a resource group, storage, AKS, ACR, PostgreSQL, Key
   Vault) and Polaris on AKS; Run 1 pre-checks; Run 1 from nothing; the
   guide and the PDF updated.
2. Raaga master and bus to AKS from the overlay; this machine's agent
   re-pointed; one day's ingestion run from here to prove nothing changed.
3. The snooketl image, the cluster agent and the `azure-aks` environment;
   the four ETL jobs moved; Run 2 from the day-1 SCD2 build; the guide and
   the PDF updated.

## If not Azure

The same two runs on AWS (S3 and Glue, both tools native to Glue; EKS with
the `eks` overlay) or GCP (GCS and BigLake's Iceberg REST endpoint,
queried from BigQuery; GKE with the `gke` overlay). The shape does not
change; the catalog and the overlay do.

## Said now

- Polaris is a component the platform runs rather than a service the cloud
  provides; that is the price of an open catalog on Azure, and it is the
  same catalog on every cloud, which is worth something.
- Upload time paces Run 1; nothing paces Run 2 but the SCD2 build.
- Custody and Keyring stay here in both runs. The cluster, and any reader
  in Azure, see ciphertext, tokens, pseudonyms and masks, and join on
  them: the stream's pseudonymised email joins the profile's without either
  being readable there. That is a paragraph for the guide.
- Moving the master is the one step that changes an operator's habits: the
  console's address. Everything else looks the same from the chair.
