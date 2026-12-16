#!/bin/sh
# The KYC table's schema change on Postgres, as oracle/day4-schema.sh makes it
# on Oracle: LOYALTY_TIER added (derived from the credit score), PREFERRED_LANG
# dropped.
#
#   ./deploy/platform-demo/postgres/day4-schema.sh
set -eu
cd "$(dirname "$0")"
echo "postgres: day-4 schema change: add LOYALTY_TIER, drop PREFERRED_LANG"
docker exec -i -e PGOPTIONS=-cclient_min_messages=warning artio-src-pg psql -q -v ON_ERROR_STOP=1 -U artio -d sourcedb <<'SQL'
ALTER TABLE kyc.customer_profile ADD COLUMN "LOYALTY_TIER" varchar(10);
UPDATE kyc.customer_profile SET "LOYALTY_TIER" = CASE WHEN "CREDIT_SCORE" >= 800 THEN 'PLATINUM'
  WHEN "CREDIT_SCORE" >= 700 THEN 'GOLD' WHEN "CREDIT_SCORE" >= 600 THEN 'SILVER' ELSE 'BLUE' END;
ALTER TABLE kyc.customer_profile DROP COLUMN "PREFERRED_LANG";
SQL
docker exec artio-src-pg psql -tA -U artio -d sourcedb -c "select 'columns now: ' || count(*) from information_schema.columns where table_schema = 'kyc' and table_name = 'customer_profile';" \
  -c "select 'loyalty tiers: ' || string_agg(\"LOYALTY_TIER\" || '=' || n, ', ' order by \"LOYALTY_TIER\") from (select \"LOYALTY_TIER\", count(*) n from kyc.customer_profile group by 1) t;"
