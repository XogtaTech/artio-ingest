# shellcheck shell=sh
# Sourced by env.sh and vault/env.sh. Every Artio tool reads a secret NAME
# from the owner-only file NAME_FILE names, and refuses the plain variable
# NAME unless the operator opts in with -allow-env-secrets or
# ARTIO_ALLOW_ENV_SECRETS=1. The demo does not opt in: the secrets env.sh and
# vault/env.sh gather are written here into .state/secrets/<NAME> (mode 600)
# and reach the tools as NAME_FILE, with NAME itself unset so the two never
# disagree (setting both is refused too).
#
# The list is the secrets an Artio tool reads, and every name a contract or
# catalogs file refers to as env:NAME: a reference is read as a secret
# whatever it holds, so the two that hold configuration (the local lake's S3
# endpoint, the path of the GCP key) travel as files too; the cloud SDK variables
# (AWS_SECRET_ACCESS_KEY, AZURE_CLIENT_SECRET, ...) stay in the environment,
# because the SDKs inside the tools read them there themselves and know no
# _FILE form.
ARTIO_SECRET_NAMES="ARTIO_FPE_KEY ARTIO_KEYRING_AUTH ARTIO_VAULT_AUTH VAULT_SECRET_ID VAULT_TOKEN
  KYC_DSN BRANCH_DSN CATALOG_PROPS CATALOG_CREDENTIAL POLARIS_CREDENTIAL
  ARTIO_UNITY_TOKEN ARTIO_UNITY_CLIENT_SECRET ARTIO_S3_PROPS ARTIO_ADLS_PROPS
  ARTIO_LAKE_S3_ENDPOINT ARTIO_GCP_KEY_PATH ARTIO_KAFKA_BROKERS"
for _k in PG MYSQL MARIA MSSQL ORACLE DB2 SYBASE HANA MONGODB SQLITE; do
  ARTIO_SECRET_NAMES="$ARTIO_SECRET_NAMES EHR_DSN_$_k BANK_DSN_$_k"
done
unset _k

# artio_secret_files [dir]: each name in ARTIO_SECRET_NAMES that holds a value
# becomes dir/NAME and NAME_FILE. Values are never printed.
artio_secret_files() {
  _sd="${1:-${D:?D is the demo directory}/.state/secrets}"
  (umask 077; mkdir -p "$_sd")
  # Split by command substitution, which zsh splits as sh does; a bare
  # $ARTIO_SECRET_NAMES would be one word there.
  for _n in $(printf '%s\n' "$ARTIO_SECRET_NAMES"); do
    eval "_v=\${$_n:-}"
    [ -n "$_v" ] || continue
    ( umask 077; printf '%s\n' "$_v" > "$_sd/$_n.tmp" && mv -f "$_sd/$_n.tmp" "$_sd/$_n" )
    chmod 600 "$_sd/$_n"
    unset "$_n"
    export "${_n}_FILE=$_sd/$_n"
  done
  unset _sd _n _v
}

# artio_secret NAME: the value of a secret either form holds, for the demo's
# own scripts that hand it to something other than an Artio tool (a database
# client, a Vault seed).
artio_secret() {
  eval "_v=\${$1:-}"
  if [ -z "$_v" ]; then eval "_f=\${${1}_FILE:-}"; [ -n "$_f" ] && [ -f "$_f" ] && _v=$(cat "$_f"); fi
  printf '%s' "$_v"; unset _v _f
}
