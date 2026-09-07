#!/bin/sh
# Source this to export the keys of one Vault secret into the environment
# of the shell — the cloud credentials the extract's mirror sinks and
# snook-ship read from the process environment (AWS_*, GOOGLE_*, AZURE_*).
# Logs in with the snook-run AppRole; prints nothing.
#
#   . vault/env.sh cloud/aws
#
# The contracts and the catalogs never need this: they carry vault:
# references the run resolves itself. This is for the tools that take
# their credentials from the environment and nowhere else.
# The demo directory: env.sh's own D when sourced from there — $0 is then the
# script that sourced env.sh, wherever that lives — else this file's parent.
_D="${D:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}"; [ -n "$_D" ] || _D="$PWD"
. "$_D/.state/vault/approle-snook-run.env"
# The AppRole is exported too: a tool started from this shell resolves its
# own vault: references with it (snooketl's catalogs file, the contracts).
export VAULT_ADDR VAULT_ROLE_ID VAULT_SECRET_ID
_TOK=$(curl -s -X POST "$VAULT_ADDR/v1/auth/approle/login" -d "{\"role_id\":\"$VAULT_ROLE_ID\",\"secret_id\":\"$VAULT_SECRET_ID\"}" | python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])")
eval "$(curl -s -H "X-Vault-Token: $_TOK" "$VAULT_ADDR/v1/secret/data/snook/$1" | python3 -c "
import sys,json,shlex
d=json.load(sys.stdin).get('data',{}).get('data',{})
for k,v in d.items(): print('export %s=%s' % (k, shlex.quote(v)))")"
# GCP: the service account's key travels as one base64 line and becomes a
# file only the operator can read; the catalog and the landed prefix are
# derived from the project, the catalog and the bucket, so the secret holds
# only what CloudShell produced.
if [ -n "${GOOGLE_APPLICATION_CREDENTIALS_B64:-}" ]; then
  _KEY="$_D/.state/vault/gcp-key.json"
  ( umask 077; printf '%s' "$GOOGLE_APPLICATION_CREDENTIALS_B64" | base64 -d > "$_KEY" )
  export GOOGLE_APPLICATION_CREDENTIALS="$_KEY"
  export CATALOG_URI="${CATALOG_URI:-https://biglake.googleapis.com/iceberg/v1/restcatalog}"
  export CATALOG_PROPS="${CATALOG_PROPS:-warehouse=bl://projects/$GCP_PROJECT/catalogs/$GCP_BIGLAKE_CATALOG,gcp.project=$GCP_PROJECT,gcp.catalog=$GCP_BIGLAKE_CATALOG,gcp.credentials-file=$_KEY}"
  export SNOOK_CLOUD_BUCKET="${SNOOK_CLOUD_BUCKET:-$SNOOK_GCS_BUCKET}"
  export LANDED_PREFIX="${LANDED_PREFIX:-gs://$SNOOK_GCS_BUCKET/landed}"
  unset _KEY
fi
# Azure: the cluster's kubeconfig travels as one base64 line and becomes a
# file only the operator can read; the landed prefix follows the account and
# the container; the service principal is already in the AZURE_* names every
# Azure SDK reads, which is how snook-extract, snook-load and snooketl reach
# the container. The
# catalog's credential is what cloud/azure/deploy.sh wrote after it made the
# principal in Polaris.
if [ -n "${SNOOK_ADLS_ACCOUNT:-}" ]; then
  if [ -n "${AKS_KUBECONFIG_B64:-}" ]; then
    _KC="$_D/.state/vault/aks.kubeconfig"
    ( umask 077; printf '%s' "$AKS_KUBECONFIG_B64" | base64 -d > "$_KC" ); export AKS_KUBECONFIG="$_KC"; unset _KC
  fi
  export LANDED_PREFIX="${LANDED_PREFIX:-abfss://${SNOOK_ADLS_CONTAINER:-lake}@$SNOOK_ADLS_ACCOUNT.dfs.core.windows.net/landed}"
  if [ -n "${POLARIS_CREDENTIAL:-}" ]; then
    export CATALOG_URI="${CATALOG_URI:-${POLARIS_URI:-http://snook-demo-polaris.eastus.cloudapp.azure.com:8181/api/catalog}}"
    export CATALOG_PROPS="${CATALOG_PROPS:-warehouse=snook_demo,credential=$POLARIS_CREDENTIAL,scope=PRINCIPAL_ROLE:ALL,oauth2-server-uri=$CATALOG_URI/v1/oauth/tokens}"
  fi
fi
# Databricks: the catalog is Unity's Iceberg REST endpoint on the workspace,
# and the identity is the Entra service principal already in the azure
# secret, so a token comes from Entra rather than from Databricks. Source
# cloud/azure first; this adds only what Unity needs.
if [ -n "${DATABRICKS_HOST:-}" ]; then
  export DATABRICKS_CATALOG="${DATABRICKS_CATALOG:-snook_demo}"
  # The current path: the endpoint under .../unity-catalog/iceberg is
  # deprecated and answers 400 (README finding 72). The catalog name rides
  # in the prefix Unity advertises in its config, which the client follows.
  export CATALOG_URI="https://$DATABRICKS_HOST/api/2.1/unity-catalog/iceberg-rest"
  export OAUTH_URI="https://login.microsoftonline.com/${AZURE_TENANT_ID:?the azure secret must be sourced first}/oauth2/v2.0/token"
  export CATALOG_CREDENTIAL="$AZURE_CLIENT_ID:$AZURE_CLIENT_SECRET"
  # The Azure Databricks resource: the audience an Entra token must carry.
  export CATALOG_SCOPE="2ff814a6-3304-4ab8-85cb-cd0e6f879c1d/.default"
  # The token endpoint's property is rest.authorization-url; iceberg-go
  # v0.6.0 ignores oauth2-server-uri and never reads a static "token" at
  # all, so a credential and this key are the only way in (finding 73).
  export CATALOG_PROPS="warehouse=$DATABRICKS_CATALOG,credential=$CATALOG_CREDENTIAL,scope=$CATALOG_SCOPE,rest.authorization-url=$OAUTH_URI"
  export SNOOK_UNITY_HOST="https://$DATABRICKS_HOST"
  export SNOOK_UNITY_CLIENT_ID="$AZURE_CLIENT_ID" SNOOK_UNITY_CLIENT_SECRET="$AZURE_CLIENT_SECRET"
fi
unset _TOK _D
