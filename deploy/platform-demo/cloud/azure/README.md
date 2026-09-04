# Azure

**Run 1 (this machine).** A service principal with *Storage Blob Data
Contributor* on one container of a storage account with the hierarchical
namespace; Apache Polaris on AKS (its chart, Azure Database for
PostgreSQL as its metastore) as the Iceberg catalog, since Azure has no
native one; both in Vault:

    vault/put.sh cloud/azure AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET SNOOK_ADLS_ACCOUNT SNOOK_ADLS_CONTAINER SNOOK_ADLS_SAS SNOOK_POLARIS_URI SNOOK_POLARIS_CREDENTIAL

The mirror is `abfss://<container>@<account>.dfs.core.windows.net/landed/<table>`;
the catalog is registered in the snook UI as `azure-polaris` (provider polaris).
Azure is a landing in this run; the compute is shown on EKS and GKE.
