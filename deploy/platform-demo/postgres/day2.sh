#!/bin/sh
# A business day's changes to the KYC profile on Postgres: what oracle/day2.sh
# does to Oracle's, for a run without Oracle. The day's changed rows (1% of the
# profiles unless told) land in a staging table of the generator's own shape,
# and the profile takes their city, state, branch, segment, status and
# updated_ts. The staging table always has the shape of the file, so after
# day 4's schema change the file's PREFERRED_LANG is simply not used.
#
#   ./deploy/platform-demo/postgres/day2.sh [rows] [changed]
set -eu
cd "$(dirname "$0")"
D=$(cd .. && pwd); . "$D/scale.sh"   # ARTIO_DEMO_CUSTOMERS, 100,000 unless set
ROWS="${1:-$ARTIO_DEMO_CUSTOMERS}"; CHANGED="${2:-$((ROWS / 100))}"
# The business day the changes are for: Artio Orchestra's run parameter, else day 2.
BUSINESS_DATE="${ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE:-2026-09-02}"
DAY=${BUSINESS_DATE#2026-09-}; DAY=${DAY#0}   # "02" -> 2 (sh has no 10# base prefix)
echo "postgres: applying the day-$DAY changes ($BUSINESS_DATE) to $CHANGED of $ROWS profiles"
[ -x .state/gen-customers ] || { echo "postgres/day2.sh: no profile loaded yet; run day 1 first" >&2; exit 2; }
./.state/gen-customers -rows "$ROWS" -day2 -day "$DAY" -changed "$CHANGED" -only-changed -out .state/day2.csv 2>/dev/null
psql_admin() { docker exec -i -e PGOPTIONS=-cclient_min_messages=warning artio-src-pg psql -q -v ON_ERROR_STOP=1 -U artio -d sourcedb "$@"; }
# The staging table: the original 50 columns, whatever the profile has today.
sed -e 's/^CREATE SCHEMA.*//' -e 's/CREATE TABLE kyc.customer_profile (/CREATE TABLE kyc.customer_profile_day2 (/' \
    -e 's/ NOT NULL PRIMARY KEY//' customer_profile.sql > .state/day2.sql
printf 'DROP TABLE IF EXISTS kyc.customer_profile_day2;\n' | psql_admin
psql_admin < .state/day2.sql
COLS=$(sed -n 's/^  \("[A-Z_0-9]*"\).*/\1/p' customer_profile.sql | paste -sd, -)
psql_admin -c "\\copy kyc.customer_profile_day2 ($COLS) FROM STDIN WITH (FORMAT csv)" < .state/day2.csv
psql_admin <<SQL
UPDATE kyc.customer_profile p SET
  "CITY" = d."CITY", "STATE_CD" = d."STATE_CD", "BRANCH_CODE" = d."BRANCH_CODE",
  "SEGMENT" = d."SEGMENT", "STATUS" = d."STATUS", "UPDATED_TS" = d."UPDATED_TS"
FROM kyc.customer_profile_day2 d WHERE p."CUSTOMER_ID" = d."CUSTOMER_ID";
DROP TABLE kyc.customer_profile_day2;
SQL
docker exec artio-src-pg psql -tA -U artio -d sourcedb -c "select 'customers changed on this day: ' || count(*) from kyc.customer_profile where \"UPDATED_TS\" >= date '$BUSINESS_DATE';"
rm -f .state/day2.csv .state/day2.sql
