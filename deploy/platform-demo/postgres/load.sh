#!/bin/sh
# The KYC customer profile on Postgres, for a run whose chosen databases leave
# Oracle out (run-all.sh --sources without oracle): the same table as
# oracle/load.sh makes, in the branch Postgres (artio-src-pg, database
# sourcedb), owned by its own role kyc, loaded from the same generator in the
# same chunks.
#
#   ./deploy/platform-demo/postgres/load.sh [rows] [chunk]   (rows: the demo's customer count)
#
# The kyc role's password is generated and written to .state/kyc.env (mode
# 600); the contract refers to the DSN through dsn_ref, never by value.
set -eu
cd "$(dirname "$0")"
D=$(cd .. && pwd); . "$D/scale.sh"   # ARTIO_DEMO_CUSTOMERS, 100,000 unless set
. "$D/ports.sh"                         # ARTIO_SRC_PG_PORT, as setup.sh recorded it
ROWS="${1:-$ARTIO_DEMO_CUSTOMERS}"; CHUNK="${2:-1000000}"
mkdir -p .state; chmod 700 .state; umask 077
if [ ! -f .state/kyc.env ]; then
  printf 'KYC_PASSWORD=%s\n' "$(openssl rand -hex 12)" > .state/kyc.env
fi
. ./.state/kyc.env
psql_admin() { docker exec -i -e PGOPTIONS=-cclient_min_messages=warning artio-src-pg psql -q -v ON_ERROR_STOP=1 -U artio -d sourcedb "$@"; }
printf 'DROP SCHEMA IF EXISTS kyc CASCADE;\nDROP ROLE IF EXISTS kyc;\nCREATE ROLE kyc LOGIN PASSWORD %s;\n' "'$KYC_PASSWORD'" | psql_admin >/dev/null
psql_admin < customer_profile.sql >/dev/null
printf 'KYC_DSN=postgres://kyc:%s@127.0.0.1:%s/sourcedb?sslmode=disable\n' "$KYC_PASSWORD" "$ARTIO_SRC_PG_PORT" > .state/kyc-dsn.env
if [ -x "$HOME/.artio/bin/gen-customers" ]; then ln -sf "$HOME/.artio/bin/gen-customers" .state/gen-customers
else (cd .. && go build -o postgres/.state/gen-customers ./gen-customers); fi
COLS=$(sed -n 's/^  \("[A-Z_0-9]*"\).*/\1/p' customer_profile.sql | paste -sd, -)
start=$(date +%s)
loaded=0
while [ "$loaded" -lt "$ROWS" ]; do
  this=$CHUNK; [ $((loaded + this)) -gt "$ROWS" ] && this=$((ROWS - loaded))
  ./.state/gen-customers -rows "$this" -out .state/chunk.csv -offset "$loaded" 2>/dev/null
  psql_admin -c "\\copy kyc.customer_profile ($COLS) FROM STDIN WITH (FORMAT csv)" < .state/chunk.csv
  loaded=$((loaded + this))
  printf '  %s rows loaded (%ss)\n' "$loaded" $(( $(date +%s) - start ))
done
rm -f .state/chunk.csv
psql_admin -c 'GRANT USAGE ON SCHEMA kyc TO kyc; GRANT SELECT ON ALL TABLES IN SCHEMA kyc TO kyc;' >/dev/null
docker exec artio-src-pg psql -tA -U artio -d sourcedb -c "select 'customer_profile rows: ' || count(*) from kyc.customer_profile; select 'columns: ' || count(*) from information_schema.columns where table_schema = 'kyc' and table_name = 'customer_profile';"
echo "done in $(( $(date +%s) - start ))s; DSN in .state/kyc-dsn.env"
