# Azure Databricks: Unity Catalog as the third cloud's catalog

Day 12 replaces Apache Polaris with what an Azure estate actually has:
Unity Catalog over the ADLS Gen2 container the demo already uses, with
**managed Iceberg tables** written through Unity's Iceberg REST endpoint.
No Databricks compute runs: the ETL stays on the AKS node, reading and
writing the same tables through the same catalog protocol. Polaris stays
where it is as the record of days 10 and 11.

**Why managed.** Unity's Iceberg REST endpoint accepts writes for managed
Iceberg tables only; foreign Iceberg, managed Delta and external Delta
are read-only over it, and Unity Catalog has no external Iceberg table at
all. A managed table's storage location is Unity's to choose, so the
contract lands its files where the catalog says: `landed_prefix: "@table"`
makes the loader resolve the table's own location and land under it.

## Cloud Shell, once

The Entra service principal the demo already uses (`snook-demo-runner`,
already Storage Blob Data Contributor on the account) is the identity for
the catalog too, so there is one identity and one secret for the whole
cloud. Re-export `RG`, `LOC` and `SA` from the Azure setup if the shell
has been restarted.

    export RG=snook-demo LOC=eastus SA=<the storage account>
    export SP=$(az ad sp list --display-name snook-demo-runner --query '[0].appId' -o tsv)
    export TENANT=$(az account show --query tenantId -o tsv)

    # 0. `az databricks` lives in an extension, and the resource provider is
    #    off on a new subscription. Both are one line each, once.
    az config set extension.use_dynamic_install=yes_without_prompt
    az provider register -n Microsoft.Databricks --wait

    # 1. The workspace. Premium: Unity Catalog is not on standard.
    az databricks workspace create -n snook-demo-dbx -g $RG -l $LOC --sku premium -o none
    export DBX=$(az databricks workspace show -n snook-demo-dbx -g $RG --query workspaceUrl -o tsv)

    # 2. An access connector, and its identity on the container. This is how
    #    Unity reaches the storage; the service principal's own role covers
    #    what the loader and the ETL do directly.
    az databricks access-connector create -n snook-demo-uc -g $RG -l $LOC --identity-type SystemAssigned -o none
    export CONN=$(az databricks access-connector show -n snook-demo-uc -g $RG --query id -o tsv)
    az role assignment create --role "Storage Blob Data Contributor" \
      --assignee-object-id $(az databricks access-connector show -n snook-demo-uc -g $RG --query identity.principalId -o tsv) \
      --assignee-principal-type ServicePrincipal \
      --scope $(az storage account show -n $SA -g $RG --query id -o tsv) -o none

    # 3. A token for the workspace API, from the login this shell already has.
    export TOK=$(az account get-access-token --resource 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d --query accessToken -o tsv)
    api() { curl -sS -X "$1" "https://$DBX$2" -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' ${3:+-d "$3"}; echo; }

    # 4. The storage credential, the external location, the catalog and its schemas.
    api POST /api/2.1/unity-catalog/storage-credentials \
      "{\"name\":\"snook-demo\",\"azure_managed_identity\":{\"access_connector_id\":\"$CONN\"}}"
    api POST /api/2.1/unity-catalog/external-locations \
      "{\"name\":\"snook-demo\",\"url\":\"abfss://lake@$SA.dfs.core.windows.net/uc\",\"credential_name\":\"snook-demo\"}"
    api POST /api/2.1/unity-catalog/catalogs \
      "{\"name\":\"snook_demo\",\"storage_root\":\"abfss://lake@$SA.dfs.core.windows.net/uc\"}"
    for s in raw silver gold probe; do
      api POST /api/2.1/unity-catalog/schemas "{\"name\":\"$s\",\"catalog_name\":\"snook_demo\"}"
    done

    # 5. The service principal in the workspace, and what it may do.
    api POST /api/2.0/preview/scim/v2/ServicePrincipals \
      "{\"applicationId\":\"$SP\",\"displayName\":\"snook-demo-runner\",\"entitlements\":[{\"value\":\"workspace-access\"}]}"
    api PATCH /api/2.1/unity-catalog/permissions/catalog/snook_demo \
      "{\"changes\":[{\"principal\":\"$SP\",\"add\":[\"USE_CATALOG\",\"USE_SCHEMA\",\"CREATE_TABLE\",\"MODIFY\",\"SELECT\",\"APPLY_TAG\",\"EXTERNAL_USE_SCHEMA\"]}]}"

    echo "DATABRICKS_HOST=$DBX  AZURE_TENANT_ID=$TENANT"

`EXTERNAL_USE_SCHEMA` is the grant that opens the Iceberg REST endpoint to
an outside writer, and **External data access must also be enabled on the
metastore** (Catalog, then Settings, then the metastore, in the workspace
UI; a metastore admin action). Without either, every REST call answers 403.

## Into Vault, on this machine

    vault/put.sh cloud/databricks DATABRICKS_HOST DATABRICKS_CATALOG

`DATABRICKS_HOST` is the workspace URL without the scheme
(`adb-<id>.<n>.azuredatabricks.net`); `DATABRICKS_CATALOG` is
`snook_demo`. The client id, the secret and the tenant are already in
`secret/snook/cloud/azure`, and `vault/env.sh cloud/databricks` reads both
secrets, derives the catalog's URI
(`https://<host>/api/2.1/unity-catalog/iceberg`), its token endpoint
(Entra's, `https://login.microsoftonline.com/<tenant>/oauth2/v2.0/token`)
and the properties the tools read.

## What runs where

Unity Catalog holds the tables; the ADLS container holds the files; the
AKS agent runs the pipelines against the same endpoint. Databricks itself
starts nothing. A SQL warehouse is needed only to read the tables from
Databricks' own SQL, which the guide's reading section may do and no run
depends on.
