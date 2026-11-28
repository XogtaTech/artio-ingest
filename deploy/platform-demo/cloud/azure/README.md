# Azure

The third cloud: ADLS Gen2 as the landing, Apache Polaris on AKS as the
Iceberg catalog (Azure has no native one), the same Artio Orchestra agent image on
AKS for the days when the ETL runs here. Everything below is created in
the Azure Cloud Shell (bash) by an owner of the subscription; the values
it prints go into the estate's Vault through `vault/put.sh`, never into a
file of this repository or a chat.

## Cloud Shell, once

    export RG=artio-demo LOC=eastus
    export SA=artiodemo$(tr -dc a-z0-9 </dev/urandom | head -c 8)      # storage accounts are global names
    export ACR=artiodemo$(tr -dc a-z0-9 </dev/urandom | head -c 6)
    az group create -n $RG -l $LOC -o none
    az storage account create -n $SA -g $RG -l $LOC --sku Standard_LRS --kind StorageV2 \
      --hns true --allow-blob-public-access false --min-tls-version TLS1_2 -o none
    az storage container create -n lake --account-name $SA --auth-mode login -o none
    az acr create -n $ACR -g $RG --sku Basic -o none
    az aks create -n artio-demo -g $RG -l $LOC --tier free --node-count 1 --node-vm-size Standard_D4s_v7 \
      --attach-acr $ACR --generate-ssh-keys -o none
    # The demo's identity: one service principal that writes the container,
    # pushes to the registry, and reads nothing else.
    az ad sp create-for-rbac -n artio-demo-runner --role "Storage Blob Data Contributor" \
      --scopes $(az storage account show -n $SA -g $RG --query id -o tsv) -o json
    az role assignment create --assignee $(az ad sp list --display-name artio-demo-runner --query '[0].appId' -o tsv) \
      --role AcrPush --scope $(az acr show -n $ACR -g $RG --query id -o tsv) -o none
    # The cluster's admin kubeconfig, as one line for Vault.
    az aks get-credentials -n artio-demo -g $RG --admin -f aks.kubeconfig --overwrite-existing
    base64 -w0 aks.kubeconfig; echo
    echo "ACR_LOGIN_SERVER=$(az acr show -n $ACR -g $RG --query loginServer -o tsv)  ARTIO_ADLS_ACCOUNT=$SA  AZURE_SUBSCRIPTION_ID=$(az account show --query id -o tsv)"

One node: a new subscription's regional quota is four vCPUs, which is one
D4 node; Polaris, its Postgres, the agent and the replicator's Job fit in
its 16 GB together, since the demo never runs two of the heavy ones at
once.

The `create-for-rbac` output holds `appId` (the client id), `password`
(the client secret) and `tenant`. The `base64` line is the kubeconfig.

## Into Vault, on this machine

    vault/put.sh cloud/azure AZURE_TENANT_ID AZURE_CLIENT_ID AZURE_CLIENT_SECRET AZURE_SUBSCRIPTION_ID AZURE_RESOURCE_GROUP ARTIO_ADLS_ACCOUNT ARTIO_ADLS_CONTAINER ACR_LOGIN_SERVER AKS_KUBECONFIG_B64

`ARTIO_ADLS_CONTAINER` is `lake`; `AZURE_RESOURCE_GROUP` is `artio-demo`.
`vault/env.sh cloud/azure` then derives what the tools read: the kubeconfig
as a file only the operator can read, `LANDED_PREFIX`
(`abfss://lake@<account>.dfs.core.windows.net/landed`), the service
principal in the `AZURE_*` variables every Azure SDK understands, and
`ARTIO_ADLS_PROPS` for artio-extract. Polaris's own credentials are made by
`cloud/azure/deploy.sh` when it installs the catalog and written to the
same secret as `POLARIS_URI`, `POLARIS_CLIENT_ID`, `POLARIS_CLIENT_SECRET`
and `CATALOG_PROPS`.

## What `cloud/azure/deploy.sh` does

Pushes the agent image built for AKS to the registry, installs Polaris
(with its own Postgres) and the Artio Orchestra agent on the cluster from the
kubeconfig in Vault, creates the `artio_demo` catalog on the ADLS
container with the service principal as Polaris's storage identity, and
registers the catalog's credentials in Vault. Idempotent. `PUSH=0` leaves
the image alone.

## Tearing down

    az group delete -n artio-demo --yes --no-wait

deletes the cluster, the registry, the storage account and everything in
them; the service principal is separate: `az ad sp delete --id <appId>`.
