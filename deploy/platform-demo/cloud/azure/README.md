# Azure

**Run 1 (this machine), as planned.** A service principal with *Storage Blob
Data Contributor* on one container of a storage account with the
hierarchical namespace; Apache Polaris on AKS (its chart, Azure Database for
PostgreSQL as its metastore) as the Iceberg catalog, since Azure has no
native one; both in Vault:

    vault/put.sh cloud/azure AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET SNOOK_ADLS_ACCOUNT SNOOK_ADLS_CONTAINER SNOOK_ADLS_SAS SNOOK_POLARIS_URI SNOOK_POLARIS_CREDENTIAL

The mirror would be `abfss://<container>@<account>.dfs.core.windows.net/landed/<table>`,
the catalog registered in the snook UI as `azure-polaris` (provider
`polaris`, which snook-load knows). `env.sh` accepts `azure` as a target
and `vault/env.sh cloud/azure` exports whatever keys the secret holds.

Nothing else exists yet: this directory holds no scripts, chart values or
manifests, none of the contracts in `contracts/` names an Azure mirror, and
no tool in the repository reads the `SNOOK_ADLS_*` or `SNOOK_POLARIS_*`
names. Azure was to be a landing only; the compute is shown on EKS and GKE.
