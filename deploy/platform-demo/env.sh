# shellcheck shell=sh
# Source this before running anything in the platform demo. Secrets come
# from .state/*.env (mode 600, git-ignored); nothing here is a value. They
# reach the Artio tools as NAME_FILE, never as the plain variable: the tools
# refuse a secret in the environment unless told -allow-env-secrets, and the
# demo does not tell them (secret-files.sh, at the end of this file).
# Where this file is: bash and zsh say so, but a POSIX sh (dash on Linux)
# gives the sourcing script's $0, so a guess that does not hold env.sh falls
# back to the D its caller already set to this directory.
# shellcheck disable=SC3028 # BASH_SOURCE where the shell has it (bash as sh); $0 and the fallback below where it does not
_env_dir="$(cd "$(dirname "${BASH_SOURCE:-$0}")" && pwd)"
if [ -f "$_env_dir/env.sh" ] && [ -f "$_env_dir/ports.sh" ]; then D=$_env_dir
elif [ -z "${D:-}" ] || [ ! -f "$D/env.sh" ]; then
  echo "env.sh: cannot tell where the demo is; set D to its directory, or source it from bash or zsh" >&2; return 1 2>/dev/null || exit 1
fi
unset _env_dir
mkdir -p "$D/.state"
if [ ! -f "$D/.state/fpe.env" ]; then     # generated once, never printed
  (umask 077; echo "ARTIO_FPE_KEY=$(openssl rand -hex 32)" > "$D/.state/fpe.env")
fi
# SAP HANA's master password (the SYSTEM user's), for the EHR and bank sets'
# hana kind: generated once, never printed. HANA wants upper and lower case
# and a digit; estate.sh hands it to the container as its password file.
if [ ! -f "$D/.state/hana.env" ]; then
  (umask 077; echo "ARTIO_HANA_PASSWORD=Hx$(openssl rand -hex 12)7" > "$D/.state/hana.env")
fi
# MongoDB's root password, for the EHR and bank sets' mongodb kind: generated
# once, never printed; estate.sh hands it to the container.
if [ ! -f "$D/.state/mongodb.env" ]; then
  (umask 077; echo "ARTIO_MONGODB_PASSWORD=Mx$(openssl rand -hex 12)7" > "$D/.state/mongodb.env")
fi
# Every host port, as setup.sh chose and recorded them (.state/ports.env).
. "$D/ports.sh"
set -a
. "$D/.state/fpe.env"                                                   # ARTIO_FPE_KEY: fpe and pseudonymize
# The bank's core database, where the KYC profile lives: oracle, or postgres
# for a run whose chosen databases leave Oracle out (run-all.sh writes it).
ARTIO_CORE_DB=${ARTIO_CORE_DB:-$(cat "$D/.state/core-db" 2>/dev/null || echo oracle)}
# shellcheck source=/dev/null # written at run time by <core>/load.sh
[ -f "$D/$ARTIO_CORE_DB/.state/kyc-dsn.env" ] && . "$D/$ARTIO_CORE_DB/.state/kyc-dsn.env"  # KYC_DSN: written by <core>/load.sh
set +a
export ARTIO_CORE_DB
# The demo runs on one machine and reaches Custody, Keyring, Orchestra and
# the dev Vault over plain http on loopback. Artio refuses plain http to its
# own services unless this is set, and then only to a loopback address.
export ARTIO_ALLOW_LOOPBACK_HTTP=1
export ARTIO_VAULT_URI="http://127.0.0.1:$ARTIO_CUSTODY_BATCH_PORT"      # custody's batch door, forwarded from tok-tokenize
export ARTIO_VAULT_PATH=/v1/batch/tokenize
export ARTIO_VAULT_AUTH=batch-door-in-cde            # the batch door is inside the CDE and unauthenticated
export ARTIO_VAULT_LICENCE=demo                      # lets the authoring UI offer vault-token
export ARTIO_KEYRING_URI="http://127.0.0.1:$ARTIO_KEYRING_PORT"
# Artio Keyring's service token, and nothing else from its env file (which holds the KEKs).
[ -f "$D/.state/keyring.env" ] && ARTIO_KEYRING_AUTH="$(sed -n 's/^ARTIO_KEYRING_API_TOKEN=//p' "$D/.state/keyring.env")" && export ARTIO_KEYRING_AUTH
# The EHR set's sources (ehr/ehr.sh): the dev credentials the compose file
# gives each engine, all on 127.0.0.1.
export EHR_DSN_PG="postgres://artio:artiopw@127.0.0.1:$ARTIO_SRC_PG_PORT/sourcedb?sslmode=disable"
export EHR_DSN_MYSQL="root:artio@tcp(127.0.0.1:$ARTIO_MYSQL_PORT)/emr"
export EHR_DSN_MARIA="root:artio@tcp(127.0.0.1:$ARTIO_MARIADB_PORT)/emr"
export EHR_DSN_MSSQL="sqlserver://sa:Artio_Passw0rd!@127.0.0.1:$ARTIO_MSSQL_PORT?database=master"
export EHR_DSN_ORACLE="oracle://system:artio@127.0.0.1:$ARTIO_ORACLE_PORT/FREEPDB1"
# AUTHENTICATION=SERVER: the password as it is, to a Db2 on this machine's
# loopback only. The driver's default encrypts it, which starts IBM's crypto
# library, and on some AMD processors that library spins at 100% CPU and never
# connects: 0 of 39 parallel samples connected that way, 39 of 39 this way
# (docs/native-drivers.md).
export EHR_DSN_DB2="HOSTNAME=127.0.0.1;DATABASE=emr;PORT=$ARTIO_DB2_PORT;PROTOCOL=TCPIP;UID=db2inst1;PWD=artiopass;AUTHENTICATION=SERVER"
export EHR_DSN_SYBASE="tds://sa:myPassword@127.0.0.1:$ARTIO_SYBASE_PORT/emr?charset=utf8"
# HANA is read through its connector, which takes the password alone as its
# credential; the host and user are the connection's options (ehr/ehr.py).
EHR_DSN_HANA="$(sed -n 's/^ARTIO_HANA_PASSWORD=//p' "$D/.state/hana.env")"; export EHR_DSN_HANA
# MongoDB too, through its out-of-process connector: the password alone;
# the address, user and auth database are the connection's options.
EHR_DSN_MONGODB="$(sed -n 's/^ARTIO_MONGODB_PASSWORD=//p' "$D/.state/mongodb.env")"; export EHR_DSN_MONGODB
export EHR_DSN_SQLITE="$D/.state/ehr/data/sqlite/emr.db"
# The bank set's (bank/onboard.sh): the same engines; MySQL and MariaDB keep
# it in a database of its own (Sybase and MongoDB too), HANA in a schema of its own,
# SQLite in a file of its own.
export BANK_DSN_PG="$EHR_DSN_PG"
export BANK_DSN_MYSQL="root:artio@tcp(127.0.0.1:$ARTIO_MYSQL_PORT)/bank"
export BANK_DSN_MARIA="root:artio@tcp(127.0.0.1:$ARTIO_MARIADB_PORT)/bank"
export BANK_DSN_MSSQL="$EHR_DSN_MSSQL"
export BANK_DSN_ORACLE="$EHR_DSN_ORACLE"
export BANK_DSN_DB2="$EHR_DSN_DB2"
export BANK_DSN_SYBASE="tds://sa:myPassword@127.0.0.1:$ARTIO_SYBASE_PORT/bank?charset=utf8"
export BANK_DSN_HANA="$EHR_DSN_HANA"
export BANK_DSN_MONGODB="$EHR_DSN_MONGODB"
export BANK_DSN_SQLITE="$D/.state/bank/data/sqlite/bank.db"
export BRANCH_DSN="postgres://artio:artiopw@127.0.0.1:$ARTIO_SRC_PG_PORT/sourcedb?sslmode=disable"
# The channels' Kafka, where the customer-events contract reads it
# (brokers_ref: env:ARTIO_KAFKA_BROKERS).
export ARTIO_KAFKA_BROKERS="127.0.0.1:$ARTIO_KAFKA_PORT"
export CATALOG_PROPS="warehouse=s3://warehouse/,s3.endpoint=http://localhost:$ARTIO_LAKE_PORT,s3.access-key-id=minioadmin,s3.secret-access-key=minioadmin,s3.path-style-access=true,s3.region=us-east-1"
export ARTIO_S3_PROPS="$CATALOG_PROPS"
# The estate's Vault, by AppRole: what artio-run, the authoring API and
# artio-ship log in with to resolve vault: references. The ids are written by
# vault/up.sh into .state (mode 600) and never appear here.
[ -f "$D/.state/vault/approle-artio-run.env" ] && . "$D/.state/vault/approle-artio-run.env" && export VAULT_ADDR VAULT_ROLE_ID VAULT_SECRET_ID
# The target: local (the default), aws, gcp or azure. The contracts name
# their catalogs and mirrors themselves and carry references, so the target
# changes only what the environment-fed tools see — the extract's mirror
# sinks and artio-ship — which come from that cloud's secret in Vault.
# The operator's switch: `echo aws > .state/target` and every run from then
# on — the agent's included, which has no environment of its own to set —
# carries that cloud's secret from Vault. Absent, local.
# Several targets at once — "aws gcp" — for the passes where one load lands
# on every cloud: every named cloud's secret is loaded, the first named last,
# so the generic names (CATALOG_URI, CATALOG_PROPS, LANDED_PREFIX) are the
# primary's. The contracts name each cloud's catalog by reference anyway.
export ARTIO_TARGET="${ARTIO_TARGET:-$(cat "$D/.state/target" 2>/dev/null || echo local)}"
# The words are walked without touching the positional parameters: a script
# that sources this file (run-job.sh) still holds its own arguments after.
# Each cloud's secret is named to artio_vault_env (vault/env.sh): a POSIX sh
# does not pass arguments after `.`.
_primary=""; _rest="$ARTIO_TARGET"
# shellcheck source=vault/env.sh
case " $_rest " in *" aws "*|*" gcp "*|*" azure "*) . "$D/vault/env.sh" ;; esac
while [ -n "$_rest" ]; do
  _t="${_rest%% *}"
  case "$_rest" in *" "*) _rest="${_rest#* }" ;; *) _rest="" ;; esac
  case "$_t" in
    local|"") ;;
    aws|gcp|azure) if [ -z "$_primary" ]; then _primary="$_t"; else artio_vault_env "cloud/$_t"; fi ;;
    *) echo "ARTIO_TARGET=$_t is not local, aws, gcp or azure" >&2 ;;
  esac
done
[ -n "$_primary" ] && artio_vault_env "cloud/$_primary"
unset _t _rest _primary
# Where bank-lake, the lake every contract and pipeline names, is for this
# target: one catalogs file read by artio-run, artio-etl and the authoring API.
# local is this machine's lake; any cloud target the three clouds of the run
# in GUIDE.md. ARTIO_CATALOGS_FILE set beforehand names any other.
if [ -z "${ARTIO_CATALOGS_FILE:-}" ]; then
  case "$ARTIO_TARGET" in
    # This machine's lake, rendered with the catalog port ports.sh recorded.
    local|"") ARTIO_CATALOGS_FILE="$D/.state/catalogs.local.json"
              sed "s#http://localhost:8182#http://localhost:$ARTIO_CATALOG_PORT#" "$D/catalogs/local.json" > "$ARTIO_CATALOGS_FILE.tmp" &&
                mv -f "$ARTIO_CATALOGS_FILE.tmp" "$ARTIO_CATALOGS_FILE" ;;
    *)        ARTIO_CATALOGS_FILE="$D/catalogs/clouds.json" ;;
  esac
fi
export ARTIO_CATALOGS_FILE
# Reverse pipelines: where they deliver (reverse/connections.json, with this
# machine's paths) and the vault doors they read back through. The forward
# extracts use Custody's batch door; a reverse pipeline asks the gateway, the
# one door that checks a grant. The run's identity token comes from Artio
# Orchestra (ARTIO_REVEAL_TOKEN_FILE), never from here. The connections file
# is in artio-etl's format (docs/CONFIG-FILES.md), read strictly, so it holds
# no comment: "egress" is the environment's statement that a destination is
# on premises, and artio-run admits clear values only to those (a local
# directory needs no statement); partner_bucket is a cloud drop, there to be
# refused.
export ARTIO_CONNECTIONS_FILE="$D/.state/connections.reverse.json"
# The on-site directories the file connections name: the review team's and
# the settlement team's, owner-only, as a directory of clear values should be.
(umask 077; mkdir -p "$D/.state/delivered/review" "$D/.state/delivered/settlement")
sed "s#@STATE@#$D/.state#g" "$D/reverse/connections.json" > "$ARTIO_CONNECTIONS_FILE.tmp" && mv -f "$ARTIO_CONNECTIONS_FILE.tmp" "$ARTIO_CONNECTIONS_FILE"
export ARTIO_REVEAL_CUSTODY_URI="http://127.0.0.1:$ARTIO_CUSTODY_GATEWAY_PORT"
export ARTIO_LAKE_S3_ENDPOINT="http://localhost:$ARTIO_LAKE_PORT"   # catalogs/local.json reads it
export ARTIO_STATE_DIR="$D/.state/artio-ingest-api"
export ARTIO_BROWSE_ROOTS="$D"
export OTEL_EXPORTER_OTLP_ENDPOINT="http://127.0.0.1:$ARTIO_OTLP_HTTP_PORT"
export ARTIO_PUSHGATEWAY="http://127.0.0.1:$ARTIO_PUSHGATEWAY_PORT"
export OPENLINEAGE_URL="http://localhost:$ARTIO_MARQUEZ_API_PORT"             # Marquez, where every run's column lineage goes
export LOG_FORMAT=json
# Last, so that every secret above (and any a cloud target's Vault secret
# exported) is in its final form: each becomes .state/secrets/<NAME> and
# NAME_FILE, and NAME is unset.
. "$D/secret-files.sh"
artio_secret_files
