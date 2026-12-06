#!/bin/sh
# Day 2 for the customer profile: the same customers, with a fraction of them
# changed the way a KYC profile changes — a move (new city and branch), a
# segment change, or a closure — each stamped updated_ts = 2026-09-02, so the
# incremental extract's watermark picks up exactly these rows.
#
#   ./deploy/platform-demo/oracle/day2.sh [rows] [changed]   (the demo's customer count and 1% of it)
set -eu
cd "$(dirname "$0")"
D=$(cd .. && pwd); . "$D/scale.sh"   # ARTIO_DEMO_CUSTOMERS, 100,000 unless set
ROWS="${1:-$ARTIO_DEMO_CUSTOMERS}"; CHANGED="${2:-$((ROWS / 100))}"
# The business day the changes are for: Artio Orchestra's run parameter, else day 2.
BUSINESS_DATE="${ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE:-2026-09-02}"
DAY=${BUSINESS_DATE#2026-09-}; DAY=${DAY#0}   # "02" -> 2 (sh has no 10# base prefix)
echo "oracle: applying the day-$DAY changes ($BUSINESS_DATE) to $CHANGED of $ROWS profiles"
. ./.state/kyc.env
./.state/gen-customers -rows "$ROWS" -day2 -day "$DAY" -changed "$CHANGED" -only-changed -out .state/day2.csv 2>/dev/null
chmod 644 .state/day2.csv
docker cp -q .state/day2.csv artio-src-oracle:/tmp/day2.csv
# The staging table takes the source's shape as it is today. After day 4's
# schema change the file still carries PREFERRED_LANG, which the table no
# longer has: that field is then skipped (FILLER), and LOYALTY_TIER, derived
# from a column the day's changes do not touch, needs no value from the file.
HAS_LANG=$(docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" <<'SQL' | tr -d ' \t\r\n'
set pages 0 feed off head off
SELECT COUNT(*) FROM user_tab_columns WHERE table_name = 'CUSTOMER_PROFILE' AND column_name = 'PREFERRED_LANG';
exit
SQL
)
SKIP=""; [ "$HAS_LANG" = 0 ] && SKIP='s/preferred_lang,/preferred_lang FILLER,/' && echo "oracle: PREFERRED_LANG is gone from the table; the file's field is skipped"
sed -e 's/APPEND INTO TABLE customer_profile/TRUNCATE INTO TABLE customer_profile_day2/' -e "$SKIP" customer_profile.ctl > .state/day2.ctl
docker cp -q .state/day2.ctl artio-src-oracle:/tmp/day2.ctl
docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1" <<'SQL' >/dev/null
whenever sqlerror continue
DROP TABLE customer_profile_day2 PURGE;
whenever sqlerror exit failure
CREATE TABLE customer_profile_day2 AS SELECT * FROM customer_profile WHERE 1 = 0;
exit
SQL
rc=0; docker exec artio-src-oracle bash -c "cd /tmp && sqlldr kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1 control=day2.ctl data=day2.csv log=day2.log bad=day2.bad silent=all" || rc=$?
[ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || { docker exec artio-src-oracle tail -20 /tmp/day2.log; exit 1; }
sed "s/__BUSINESS_DATE__/$BUSINESS_DATE/" <<'SQL' | docker exec -i artio-src-oracle bash -c "sqlplus -s kyc/$KYC_PASSWORD@//localhost:1521/FREEPDB1"
set pages 0 feed off
MERGE INTO customer_profile p USING customer_profile_day2 d ON (p.customer_id = d.customer_id)
WHEN MATCHED THEN UPDATE SET
  p.city = d.city, p.state_cd = d.state_cd, p.branch_code = d.branch_code, p.segment = d.segment,
  p.status = d.status, p.updated_ts = d.updated_ts;
COMMIT;
SELECT 'customers changed on this day: ' || COUNT(*) FROM customer_profile WHERE updated_ts >= DATE '__BUSINESS_DATE__';
exit
SQL
docker exec -u 0 artio-src-oracle rm -f /tmp/day2.csv /tmp/day2.bad
rm -f .state/day2.csv
