# GCP

**Run 1 (this machine).** A service account for the demo with
`roles/storage.objectAdmin` on the bucket, `roles/biglake.admin` and
`roles/bigquery.dataEditor` on one dataset; its key in Vault:

    vault/put.sh cloud/gcp GOOGLE_APPLICATION_CREDENTIALS_JSON GCP_PROJECT SNOOK_GCS_BUCKET SNOOK_BIGLAKE_REST_URI

The mirror is `gs://<bucket>/landed/<table>`; the catalog is BigLake
Metastore's Iceberg REST endpoint, registered in the snook UI as
`gcp-biglake` (provider rest); BigQuery reads the tables as BigLake
Iceberg tables.

**Run 2 (GKE).** Raaga's `raaga/deploy/overlays/gke` with workload
identity: a Kubernetes service account for the runtime pods bound to a
Google service account with the roles above; the snooketl image in
Artifact Registry; the target environment reference `gcp-gke`. The
pipelines are the same files with the catalog name changed to
`gcp-biglake` and the branch master's connection to its Cloud SQL
address — the diff that carries the argument.
