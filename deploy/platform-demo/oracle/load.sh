#!/bin/sh
# Create the KYC schema in the running artio-src-oracle and load the
# customer profile with SQL*Loader in direct path, one chunk at a time so
# the container never holds more than one chunk of CSV.
#
#   ./deploy/platform-demo/oracle/load.sh [rows] [chunk]   (rows: the demo's customer count)
#
# The KYC user's password is generated and written to .state/kyc.env
# (mode 600); the contracts refer to it through dsn_ref, never by value.
set -eu
cd "$(dirname "$0")"
D=$(cd .. && pwd); . "$D/scale.sh"   # ARTIO_DEMO_CUSTOMERS, 100,000 unless set
. "$D/ports.sh"                         # ARTIO_ORACLE_PORT, as setup.sh recorded it
ROWS="${1:-$ARTIO_DEMO_CUSTOMERS}"; CHUNK="${2:-1000000}"
mkdir -p .state; chmod 700 .state; umask 077
if [ ! -f .state/kyc.env ]; then
  printf 'KYC_PASSWORD=%s\n' "$(openssl rand -hex 12)" > .state/kyc.env
fi
. ./.state/kyc.env
sql() { docker exec -i artio-src-oracle bash -c 'sqlplus -s system/$ORACLE_PASSWORD@//localhost:1521/FREEPDB1'; }
printf "whenever sqlerror continue\nDROP USER kyc CASCADE;\nwhenever sqlerror exit failure\nCREATE USER kyc IDENTIFIED BY \"%s\" DEFAULT TABLESPACE users QUOTA UNLIMITED ON users;\nGRANT CREATE SESSION, CREATE TABLE TO kyc;\nexit\n" "$KYC_PASSWORD" | sql >/dev/null
docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" < customer_profile.sql >/dev/null
docker cp customer_profile.ctl artio-src-oracle:/tmp/customer_profile.ctl
printf 'KYC_DSN=oracle://kyc:%s@localhost:%s/FREEPDB1\n' "$KYC_PASSWORD" "$ARTIO_ORACLE_PORT" > .state/kyc-dsn.env
if [ -x "$HOME/.artio/bin/gen-customers" ]; then ln -sf "$HOME/.artio/bin/gen-customers" .state/gen-customers
else (cd .. && go build -o oracle/.state/gen-customers ./gen-customers); fi
start=$(date +%s)
n=0; loaded=0
while [ "$loaded" -lt "$ROWS" ]; do
  this=$CHUNK; [ $((loaded + this)) -gt "$ROWS" ] && this=$((ROWS - loaded))
  ./.state/gen-customers -rows "$this" -out .state/chunk.csv -offset "$loaded" 2>/dev/null
  chmod 644 .state/chunk.csv   # the container's oracle user must read what docker cp lands
  docker cp -q .state/chunk.csv artio-src-oracle:/tmp/chunk.csv
  # sqlldr exits 0 on success and 2 on a warning (an option it ignored in
  # direct path); 1 and 3 are real failures.
  rc=0
  docker exec artio-src-oracle bash -c "cd /tmp && sqlldr kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1 control=customer_profile.ctl data=chunk.csv log=chunk.log bad=chunk.bad silent=all" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then docker exec artio-src-oracle tail -20 /tmp/chunk.log; exit 1; fi
  docker exec artio-src-oracle sh -c 'grep -q "^  0 Rows not loaded due to data errors" /tmp/chunk.log' || { docker exec artio-src-oracle grep -n "Rows" /tmp/chunk.log; exit 1; }
  docker exec -u 0 artio-src-oracle rm -f /tmp/chunk.csv /tmp/chunk.bad
  loaded=$((loaded + this)); n=$((n + 1))
  printf '  %s rows loaded (%ss)\n' "$loaded" $(( $(date +%s) - start ))
done
rm -f .state/chunk.csv
docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" <<'SQL'
set pages 0 feed off
select 'customer_profile rows: ' || count(*) from customer_profile;
select 'columns: ' || count(*) from user_tab_columns where table_name = 'CUSTOMER_PROFILE';
exit
SQL
echo "done in $(( $(date +%s) - start ))s; DSN in .state/kyc-dsn.env"
