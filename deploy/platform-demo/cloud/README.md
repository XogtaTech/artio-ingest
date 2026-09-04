# cloud/ — what the multi-cloud runs need, by cloud

Everything here is configuration the runs read or an operator applies;
no value in this directory is a secret. Credentials live in the estate's
Vault (`vault/put.sh cloud/<cloud> …`) and reach the tools by reference.

| Directory | Holds |
|---|---|
| `aws/` | the IAM policy for this machine's principal (Run 1), the runtime and agent roles for EKS (Run 2), and the values for Raaga's `eks` overlay |
| `gcp/` | the service-account roles for this machine (Run 1), the workload-identity bindings for GKE (Run 2), and the values for Raaga's `gke` overlay |
| `azure/` | the role assignments for this machine's service principal, and the Polaris chart values for AKS — the catalog the platform brings, since Azure has no native Iceberg catalog |

The Vault paths the runs read, one secret per cloud, each with the keys
its tools expect:

    secret/snook/cloud/aws        AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY SNOOK_CLOUD_BUCKET SNOOK_GLUE_DATABASE
    secret/snook/cloud/gcp        GOOGLE_APPLICATION_CREDENTIALS_JSON GCP_PROJECT SNOOK_GCS_BUCKET SNOOK_BIGLAKE_REST_URI
    secret/snook/cloud/azure      AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET SNOOK_ADLS_ACCOUNT SNOOK_ADLS_CONTAINER SNOOK_ADLS_SAS SNOOK_POLARIS_URI SNOOK_POLARIS_CREDENTIAL
    secret/snook/cloud/snowflake  SNOWFLAKE_ACCOUNT SNOWFLAKE_USER SNOWFLAKE_PASSWORD SNOWFLAKE_ROLE SNOWFLAKE_WAREHOUSE SNOWFLAKE_DATABASE
    secret/snook/cloud/databricks SNOOK_UNITY_HOST SNOOK_UNITY_TOKEN SNOOK_UNITY_WAREHOUSE_ID DATABRICKS_CATALOG DATABRICKS_SCHEMA

`env.sh` selects a target with `SNOOK_TARGET` (local, the default; aws;
gcp; azure) and points `CATALOG_PROPS`, the store properties and the
mirrors at that cloud by reference. The contracts and the pipelines are
edited in the UIs to name the catalogs; nothing in them is a value.
