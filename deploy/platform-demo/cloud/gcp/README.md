# GCP

**Run 1 (this machine).** Ingestion from here to GCS under BigLake
metastore's Iceberg REST catalog, the same way the AWS pass went to S3
under Glue: the contracts re-pointed at a catalog registered as
`gcp-biglake` (provider `biglake`, properties by Vault reference), the
landed prefix on a bucket made for the demo. The loader opens BigLake as
an Iceberg REST catalog with a Google OAuth2 bearer token minted from the
service account's key at open, the billing project in the
`x-goog-user-project` header and the warehouse
`bl://projects/<project>/catalogs/<catalog>`; the data files go through
GCS with the same key.

**In Cloud Shell**, as an owner of the project (bucket names are global;
the catalog is regional and the bucket must be in its region):

    export PROJECT=$(gcloud config get-value project); export REGION=us-central1
    export BUCKET=snook-demo-$PROJECT-$(date +%y%m%d)
    gcloud services enable biglake.googleapis.com storage.googleapis.com bigquery.googleapis.com
    gcloud storage buckets create gs://$BUCKET --location=$REGION --uniform-bucket-level-access
    gcloud biglake iceberg catalogs create snook_demo --project $PROJECT --catalog-type biglake \
        --default-location gs://$BUCKET/warehouse --credential-mode end-user
    gcloud iam service-accounts create snook-demo-runner --display-name "snook demo runner"
    export SA=snook-demo-runner@$PROJECT.iam.gserviceaccount.com
    gcloud projects add-iam-policy-binding $PROJECT --member serviceAccount:$SA --role roles/biglake.admin
    gcloud projects add-iam-policy-binding $PROJECT --member serviceAccount:$SA --role roles/serviceusage.serviceUsageConsumer
    gcloud storage buckets add-iam-policy-binding gs://$BUCKET --member serviceAccount:$SA --role roles/storage.objectAdmin
    gcloud iam service-accounts keys create key.json --iam-account $SA
    echo; echo "PROJECT=$PROJECT BUCKET=$BUCKET CATALOG=snook_demo"; base64 -w0 key.json; echo; rm key.json

Then here, the one-line key and the three names into the estate's Vault
(prompted, never echoed), and the target switched:

    vault/put.sh cloud/gcp GCP_PROJECT SNOOK_GCS_BUCKET GCP_BIGLAKE_CATALOG GOOGLE_APPLICATION_CREDENTIALS_B64
    echo gcp > .state/target

`vault/env.sh cloud/gcp` writes the key to `.state/vault/gcp-key.json`
(mode 600, git-ignored) and derives `CATALOG_URI`, `CATALOG_PROPS` and
`LANDED_PREFIX` from the names; nothing else is stored.

**Pre-checks** (`evidence/cloud/gcp-prechecks.txt`): the catalog
answered; the loader created `snook_demo.branch` through BigLake,
refused a replayed manifest, replaced its partition and evolved its
schema; snooketl read it back through `etl/catalogs.gcp.json`, which
names the catalog by kind `biglake` and carries only references; the
uplink to GCS ran at 16 MB/s. Every step passed the first time.

**Run 2 (GKE).** The ETL for GCP's lake runs in GCP: a second Raaga agent,
`gke-agent`, in a GKE Autopilot cluster, serving the environment `gcp-gke`
the master already knows, reaching BigLake and the bucket through
Workload Identity — the agent's Kubernetes service account bound to the
Google service account above, no key in the cluster. The pipelines are
the same files with the catalog name changed to `gcp-biglake`. In Cloud
Shell, with `PROJECT`, `REGION` and `SA` as before:

    gcloud services enable container.googleapis.com artifactregistry.googleapis.com
    gcloud artifacts repositories create snook-demo --repository-format=docker --location=$REGION
    gcloud container clusters create-auto snook-demo --region $REGION --release-channel regular
    gcloud iam service-accounts add-iam-policy-binding $SA --role roles/iam.workloadIdentityUser \
        --member "serviceAccount:$PROJECT.svc.id.goog[raaga/raaga-agent]"
    gcloud artifacts repositories add-iam-policy-binding snook-demo --location=$REGION \
        --member serviceAccount:$SA --role roles/artifactregistry.writer
    gcloud projects add-iam-policy-binding $PROJECT --member serviceAccount:$SA --role roles/container.developer

Autopilot bills the pods' requests, not nodes: the agent's 6 Gi and half a
CPU come to about $0.25/h while it runs, nothing while it is scaled to
zero. This machine has no gcloud: `cloud/gcp/deploy.sh` mints a token from
the key, reads the cluster's address and CA from the GKE API into a
kubeconfig of its own (`.state/vault/gke.kubeconfig`, mode 600), pushes
the agent image to `$REGION-docker.pkg.dev/$PROJECT/snook-demo` with the
key as the registry password, and installs the agent chart pointed at the
master on EKS through the bus's public address
(`cloud/aws/k8s/bus-public.yaml`, an NLB in front of the bus; password
authentication, no TLS for the demo). Run it as

    . vault/env.sh cloud/gcp && . vault/env.sh cloud/aws && RAAGA_BUS_PUBLIC_HOST=<the NLB's address> cloud/gcp/deploy.sh

It needs the AWS secret too, to read the bus DSN from the EKS cluster's
Secret; `GCP_REGION` (default `us-central1`) and `CLUSTER` (default
`snook-demo`) name the cluster; `PUSH=0` leaves the image alone. The image
it pushes is the local tag `raaga-agent-snook:gke`, built from
`cloud/aws/agent.Dockerfile` with `--build-arg CLOUD=gke`, so that
`raaga/run-job-eks.sh` takes `etl/gke/` (the pipelines re-pointed at
`gcp-biglake`), `etl/catalogs.gke.json` (the catalog by the pod's identity,
no key) and `etl/connections.gke.json` (empty). `agent-values.yaml` binds
the service account `raaga/raaga-agent` to the Google service account and
asks for 10 Gi of ephemeral storage, since the history merge spills to
`/tmp`. The jobs are registered in Raaga with
`RAAGA_ETL_ALSO="gcp-gke:gcp"` (every ETL job again as `<job>-gcp` in
`gcp-gke`) and, when GCP is the primary, `RAAGA_ETL_PRIMARY=gcp-gke`.
