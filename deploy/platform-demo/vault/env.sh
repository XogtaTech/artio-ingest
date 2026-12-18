#!/bin/sh
# shellcheck shell=sh
# Exports the keys of one Vault secret into the environment of the shell —
# the cloud credentials the extract's mirror sinks and artio-ship read from
# the process environment (AWS_*, GOOGLE_*, AZURE_*). Logs in with the
# artio-run AppRole; prints no value.
#
# Typed into an interactive bash or zsh:
#
#   . vault/env.sh cloud/aws
#
# From a script, whatever its shell: source the file without arguments and
# name the secret to the function it defines. A POSIX sh does not pass the
# arguments after `.` to the sourced file (dash hands it the caller's own),
# so a script never relies on them.
#
#   . "$D/vault/env.sh"; artio_vault_env cloud/aws
#
# Several secrets accumulate (cloud/artio/daemon.sh loads all four); loading
# one again first removes the keys it loaded before. Keys are taken only if
# they are environment names (^[A-Z_][A-Z0-9_]*$) and not one the shell
# itself runs on; values are assigned, never evaluated. A failed login or
# fetch, or a refused key, loads nothing, removes what that secret loaded
# before, and returns non-zero.
#
# The contracts and the catalogs never need this: they carry vault:
# references the run resolves itself. This is for the tools that take
# their credentials from the environment and nowhere else.

# The demo directory: D when the caller set it, else this file's parent
# (bash and zsh name the sourced file; checked again at each call).
if [ -n "${D:-}" ] && [ -f "$D/vault/env.sh" ]; then _ARTIO_VAULT_DEMO=$D
else
  # shellcheck disable=SC3028,SC2128 # BASH_SOURCE where bash has it; $0 is the file under zsh.
  _ARTIO_VAULT_DEMO=$(cd "$(dirname "${BASH_SOURCE:-$0}")/.." 2>/dev/null && pwd) || _ARTIO_VAULT_DEMO=
fi

# _artio_vault_forget PATH: unset the keys an earlier load of PATH set, and
# their _FILE forms, and drop them from the record.
_artio_vault_forget() {
  _avf_keep=""
  while IFS=' ' read -r _avf_p _avf_k; do
    [ -n "$_avf_p" ] || continue
    if [ "$_avf_p" = "$1" ]; then unset "$_avf_k" "${_avf_k}_FILE"
    else _avf_keep="$_avf_keep$_avf_p $_avf_k
"
    fi
  done <<EOF
${_ARTIO_VAULT_LOADED:-}
EOF
  _ARTIO_VAULT_LOADED=$_avf_keep
  unset _avf_keep _avf_p _avf_k
}

# artio_vault_env PATH: load secret/artio/PATH (cloud/aws, cloud/gcp,
# cloud/azure, cloud/databricks).
artio_vault_env() {
  case "${1:-}" in
    cloud/*[!a-z0-9_-]*|cloud/) echo "artio_vault_env: not a secret path: ${1:-}" >&2; return 2 ;;
    cloud/*) ;;
    *) echo "usage: artio_vault_env cloud/<aws|gcp|azure|databricks>" >&2; return 2 ;;
  esac
  _av_path=$1; _av_d=$_ARTIO_VAULT_DEMO
  if [ -z "$_av_d" ] || [ ! -f "$_av_d/.state/vault/approle-artio-run.env" ]; then
    echo "artio_vault_env: no AppRole at ${_av_d:-?}/.state/vault/approle-artio-run.env (vault/up.sh; or set D to the demo directory)" >&2
    _artio_vault_forget "$_av_path"; unset _av_path _av_d; return 1
  fi
  # shellcheck source=/dev/null # written by vault/up.sh
  . "$_av_d/.state/vault/approle-artio-run.env"
  # A shell that sourced env.sh already has the secret_id as a file; one form only.
  unset VAULT_SECRET_ID_FILE
  # The AppRole is exported too: a tool started from this shell resolves its
  # own vault: references with it (artio-etl's catalogs file, the contracts).
  export VAULT_ADDR VAULT_ROLE_ID VAULT_SECRET_ID
  # Each line KEY BASE64VALUE; python3 refuses the whole secret on any key
  # that is not an environment name or is one the shell runs on, on a value
  # that is not a string, and on an empty secret.
  if ! _av_tok=$(curl -sf -X POST "$VAULT_ADDR/v1/auth/approle/login" -d "{\"role_id\":\"$VAULT_ROLE_ID\",\"secret_id\":\"$VAULT_SECRET_ID\"}" |
        python3 -c "import sys,json; print(json.load(sys.stdin)['auth']['client_token'])" 2>/dev/null) || [ -z "$_av_tok" ] ||
     ! _av_lines=$(curl -sf -H "X-Vault-Token: $_av_tok" "$VAULT_ADDR/v1/secret/data/artio/$_av_path" | python3 -c '
import sys, json, re, base64
try:
    d = json.load(sys.stdin).get("data", {}).get("data") or {}
except (ValueError, AttributeError):
    sys.exit("no secret in the response")
deny = {"PATH", "IFS", "HOME", "SHELL", "ENV", "BASH_ENV", "CDPATH", "PS1", "PS2", "PS4", "PWD", "OLDPWD", "OPTIND", "OPTARG", "PPID", "UID", "EUID"}
bad = [k for k in d if not re.fullmatch(r"[A-Z_][A-Z0-9_]*", k) or k in deny or k.startswith(("LD_", "DYLD_", "BASH_FUNC_", "_ARTIO_VAULT"))]
if bad or not d or not all(isinstance(v, str) for v in d.values()):
    sys.exit("refused: %s" % (", ".join(sorted(map(repr, bad))) if bad else "empty secret or a value that is not a string"))
for k, v in d.items():
    print(k, base64.b64encode(v.encode()).decode())
'); then
    echo "artio_vault_env: could not load secret/artio/$_av_path; nothing from it is set" >&2
    _artio_vault_forget "$_av_path"; unset _av_path _av_d _av_tok _av_lines; return 1
  fi
  _artio_vault_forget "$_av_path"
  while IFS=' ' read -r _av_k _av_v; do
    case "$_av_k" in ""|[!A-Z_]*|*[!A-Z0-9_]*) echo "artio_vault_env: refused key" >&2; unset _av_path _av_d _av_tok _av_lines _av_k _av_v; return 1 ;; esac
    _av_v=$(printf '%s' "$_av_v" | base64 -d; printf x); _av_v=${_av_v%x}
    export "$_av_k=$_av_v"
    _ARTIO_VAULT_LOADED="${_ARTIO_VAULT_LOADED:-}$_av_path $_av_k
"
  done <<EOF
$_av_lines
EOF
  unset _av_tok _av_lines _av_k _av_v
  # GCP: the service account's key travels as one base64 line and becomes a
  # file only the operator can read; the catalog and the landed prefix are
  # derived from the project, the catalog and the bucket, so the secret holds
  # only what CloudShell produced.
  if [ -n "${GOOGLE_APPLICATION_CREDENTIALS_B64:-}" ]; then
    _KEY="$_av_d/.state/vault/gcp-key.json"
    ( umask 077; printf '%s' "$GOOGLE_APPLICATION_CREDENTIALS_B64" | base64 -d > "$_KEY" )
    export GOOGLE_APPLICATION_CREDENTIALS="$_KEY"
    # The same path for catalogs/clouds.json's env:ARTIO_GCP_KEY_PATH, which is
    # read as a file (secret-files.sh); GOOGLE_APPLICATION_CREDENTIALS itself
    # stays a variable, for the Google SDKs that read it there.
    export ARTIO_GCP_KEY_PATH="$_KEY"
    export CATALOG_URI="${CATALOG_URI:-https://biglake.googleapis.com/iceberg/v1/restcatalog}"
    export CATALOG_PROPS="${CATALOG_PROPS:-warehouse=bl://projects/$GCP_PROJECT/catalogs/$GCP_BIGLAKE_CATALOG,gcp.project=$GCP_PROJECT,gcp.catalog=$GCP_BIGLAKE_CATALOG,gcp.credentials-file=$_KEY}"
    export ARTIO_CLOUD_BUCKET="${ARTIO_CLOUD_BUCKET:-$ARTIO_GCS_BUCKET}"
    export LANDED_PREFIX="${LANDED_PREFIX:-gs://$ARTIO_GCS_BUCKET/landed}"
    unset _KEY
  fi
  # Azure: the cluster's kubeconfig travels as one base64 line and becomes a
  # file only the operator can read; the landed prefix follows the account and
  # the container; the service principal is already in the AZURE_* names every
  # Azure SDK reads, which is how artio-extract, artio-load and artio-etl reach
  # the container. The
  # catalog's credential is what cloud/azure/deploy.sh wrote after it made the
  # principal in Polaris.
  if [ -n "${ARTIO_ADLS_ACCOUNT:-}" ]; then
    if [ -n "${AKS_KUBECONFIG_B64:-}" ]; then
      _KC="$_av_d/.state/vault/aks.kubeconfig"
      ( umask 077; printf '%s' "$AKS_KUBECONFIG_B64" | base64 -d > "$_KC" ); export AKS_KUBECONFIG="$_KC"; unset _KC
    fi
    export LANDED_PREFIX="${LANDED_PREFIX:-abfss://${ARTIO_ADLS_CONTAINER:-lake}@$ARTIO_ADLS_ACCOUNT.dfs.core.windows.net/landed}"
    if [ -n "${POLARIS_CREDENTIAL:-}" ]; then
      export CATALOG_URI="${CATALOG_URI:-${POLARIS_URI:-http://artio-demo-polaris.eastus.cloudapp.azure.com:8181/api/catalog}}"
      export CATALOG_PROPS="${CATALOG_PROPS:-warehouse=artio_demo,credential=$POLARIS_CREDENTIAL,scope=PRINCIPAL_ROLE:ALL,oauth2-server-uri=$CATALOG_URI/v1/oauth/tokens}"
    fi
  fi
  # Databricks: the catalog is Unity's Iceberg REST endpoint on the workspace,
  # and the identity is the Entra service principal already in the azure
  # secret, so a token comes from Entra rather than from Databricks. Source
  # cloud/azure first; this adds only what Unity needs.
  if [ -n "${DATABRICKS_HOST:-}" ]; then
    export DATABRICKS_CATALOG="${DATABRICKS_CATALOG:-artio_demo}"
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
    export ARTIO_UNITY_HOST="https://$DATABRICKS_HOST"
    export ARTIO_UNITY_CLIENT_ID="$AZURE_CLIENT_ID" ARTIO_UNITY_CLIENT_SECRET="$AZURE_CLIENT_SECRET"
  fi
  # The Artio tools read their secrets from files (secret-files.sh): the ones
  # this secret carried become .state/secrets/<NAME> and NAME_FILE. The cloud
  # SDK variables stay as they are; the SDKs read them themselves.
  # shellcheck source=SCRIPTDIR/../secret-files.sh
  . "$_av_d/secret-files.sh"; artio_secret_files "$_av_d/.state/secrets"
  unset _av_path _av_d
}

# The interactive form: typed into bash or zsh with a secret's path, load it.
# A script never takes this path (its shell is not interactive), so a
# script's own arguments are never mistaken for the secret's; and an
# interactive shell that does not pass arguments to a sourced file is told
# to use the function.
case $- in
  *i*)
    if [ -n "${BASH_VERSION:-}${ZSH_VERSION:-}" ]; then
      [ $# -eq 0 ] || artio_vault_env "$1"
    else
      echo "vault/env.sh: this shell does not pass arguments to a sourced file; load a secret with artio_vault_env cloud/<cloud>" >&2
    fi ;;
esac
