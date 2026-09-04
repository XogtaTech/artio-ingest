#!/bin/sh
# Day 4 for the customer profile: the source's schema changes, the way a
# core-banking table changes — a column the business now wants arrives
# (LOYALTY_TIER, derived from the credit score), and one nobody downstream
# used is retired (PREFERRED_LANG). The contract that reads this table has
# to be edited to match; that is the point of the day.
#
#   ./deploy/platform-demo/oracle/day4-schema.sh
set -eu
cd "$(dirname "$0")"
. ./.state/kyc.env
echo "oracle: day-4 schema change: add LOYALTY_TIER, drop PREFERRED_LANG"
docker exec -i snook-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" <<'SQL'
whenever sqlerror exit failure
ALTER TABLE customer_profile ADD (loyalty_tier VARCHAR2(10));
UPDATE customer_profile SET loyalty_tier = CASE WHEN credit_score >= 800 THEN 'PLATINUM' WHEN credit_score >= 700 THEN 'GOLD' WHEN credit_score >= 600 THEN 'SILVER' ELSE 'BLUE' END;
COMMIT;
ALTER TABLE customer_profile DROP COLUMN preferred_lang;
SELECT 'columns now: ' || COUNT(*) FROM user_tab_columns WHERE table_name = 'CUSTOMER_PROFILE';
SELECT 'loyalty tiers: ' || LISTAGG(loyalty_tier || '=' || n, ', ') WITHIN GROUP (ORDER BY loyalty_tier) FROM (SELECT loyalty_tier, COUNT(*) n FROM customer_profile GROUP BY loyalty_tier);
exit
SQL
