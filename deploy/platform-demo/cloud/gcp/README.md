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

**Run 2 (GKE).** The same Raaga master on EKS can serve a GKE agent, or a
second master runs on GKE: the `gcp-gke` environment is registered
already, served by `gke-agent`. Workload Identity binds the agent's
Kubernetes service account to the Google service account above; the
image comes from Artifact Registry; the pipelines change one field per
block — the catalog name — and the branch master's connection moves to
its Cloud SQL address.
