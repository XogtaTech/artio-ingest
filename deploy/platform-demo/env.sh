# Source this before running anything in the platform demo. Secrets come
# from .state/*.env (mode 600, git-ignored); nothing here is a value.
D="$(cd "$(dirname "${BASH_SOURCE:-$0}")" && pwd)"
mkdir -p "$D/.state"
if [ ! -f "$D/.state/fpe.env" ]; then     # generated once, never printed
  (umask 077; echo "SNOOK_FPE_KEY=$(openssl rand -hex 32)" > "$D/.state/fpe.env")
fi
set -a
. "$D/.state/fpe.env"                                                   # SNOOK_FPE_KEY: fpe and pseudonymize
[ -f "$D/oracle/.state/kyc-dsn.env" ] && . "$D/oracle/.state/kyc-dsn.env"  # KYC_DSN: written by oracle/load.sh
set +a
export SNOOK_VAULT_URI=http://127.0.0.1:18081       # custody's batch door, forwarded from tok-tokenize
export SNOOK_VAULT_PATH=/v1/batch/tokenize
export SNOOK_VAULT_AUTH=batch-door-in-cde            # the batch door is inside the CDE and unauthenticated
export SNOOK_VAULT_LICENCE=demo                      # lets the authoring UI offer vault-token
export SNOOK_KEYRING_URI=http://127.0.0.1:18090
# Keyring's service token, and nothing else from its env file (which holds the KEKs).
[ -f "$D/.state/keyring.env" ] && export SNOOK_KEYRING_AUTH="$(sed -n 's/^KEYRING_API_TOKEN=//p' "$D/.state/keyring.env")"
export BRANCH_DSN='postgres://snook:snookpw@127.0.0.1:5433/sourcedb?sslmode=disable'
export CATALOG_PROPS='warehouse=s3://warehouse/,s3.endpoint=http://localhost:9000,s3.access-key-id=minioadmin,s3.secret-access-key=minioadmin,s3.path-style-access=true,s3.region=us-east-1'
export SNOOK_S3_PROPS="$CATALOG_PROPS"
# The estate's Vault, by AppRole: what snook-run, the authoring API and
# snook-ship log in with to resolve vault: references. The ids are written by
# vault/up.sh into .state (mode 600) and never appear here.
[ -f "$D/.state/vault/approle-snook-run.env" ] && . "$D/.state/vault/approle-snook-run.env" && export VAULT_ADDR VAULT_ROLE_ID VAULT_SECRET_ID
# The target: local (the default), aws, gcp or azure. The contracts name
# their catalogs and mirrors themselves and carry references, so the target
# changes only what the environment-fed tools see — the extract's mirror
# sinks and snook-ship — which come from that cloud's secret in Vault.
# The operator's switch: `echo aws > .state/target` and every run from then
# on — the agent's included, which has no environment of its own to set —
# carries that cloud's secret from Vault. Absent, local.
# Several targets at once — "aws gcp" — for the passes where one load lands
# on every cloud: every named cloud's secret is loaded, the first named last,
# so the generic names (CATALOG_URI, CATALOG_PROPS, LANDED_PREFIX) are the
# primary's. The contracts name each cloud's catalog by reference anyway.
export SNOOK_TARGET="${SNOOK_TARGET:-$(cat "$D/.state/target" 2>/dev/null || echo local)}"
# The words are walked without touching the positional parameters: a script
# that sources this file (run-job.sh) still holds its own arguments after.
_primary=""; _rest="$SNOOK_TARGET"
while [ -n "$_rest" ]; do
  _t="${_rest%% *}"
  case "$_rest" in *" "*) _rest="${_rest#* }" ;; *) _rest="" ;; esac
  case "$_t" in
    local|"") ;;
    aws|gcp|azure) [ -z "$_primary" ] && _primary="$_t" || . "$D/vault/env.sh" "cloud/$_t" ;;
    *) echo "SNOOK_TARGET=$_t is not local, aws, gcp or azure" >&2 ;;
  esac
done
[ -n "$_primary" ] && . "$D/vault/env.sh" "cloud/$_primary"
unset _t _rest _primary
export SNOOK_STATE_DIR="$D/.state/snook-api"
export SNOOK_BROWSE_ROOTS="$D"
export OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318
export SNOOK_PUSHGATEWAY=http://127.0.0.1:9093
export OPENLINEAGE_URL=http://localhost:5051              # Marquez, where every run's column lineage goes
export LOG_FORMAT=json
