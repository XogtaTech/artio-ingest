#!/bin/sh
# A business day's changes to the Postgres profile, as oracle/day2.sh makes
# them to Oracle: a fraction of customers move (city and branch), change
# segment or close, each stamped updated_ts = the business date.
#
#   scale-gcp/kyc-pg/day-changes.sh <rows> <changed> <business_date>
set -eu
cd "$(dirname "$0")"
ROWS=${1:?rows}; CHANGED=${2:?changed}; BD=${3:?business_date}
DAY=${BD#2026-09-}; DAY=${DAY#0}   # "02" -> 2 (sh has no 10# base prefix)
psql() { docker exec -i artio-src-kyc psql -v ON_ERROR_STOP=1 -q -U kyc -d kyc "$@"; }
psql <<'SQL'
DROP TABLE IF EXISTS kyc.day_changes;
CREATE UNLOGGED TABLE kyc.day_changes (LIKE kyc.customer_profile INCLUDING DEFAULTS);
ALTER TABLE kyc.day_changes DROP COLUMN "LOYALTY_TIER";
ALTER TABLE kyc.day_changes ADD COLUMN "PREFERRED_LANG" char(2);
SQL
COLS='"CUSTOMER_ID","CUST_TYPE","TITLE","FIRST_NAME","MIDDLE_NAME","LAST_NAME","SUFFIX","GENDER","DOB","SSN","NATIONALITY","MARITAL_STATUS","EMAIL","PHONE_MOBILE","PHONE_HOME","PHONE_WORK","ADDR_LINE1","ADDR_LINE2","CITY","STATE_CD","POSTAL_CD","COUNTRY_CD","RESIDENCE_SINCE","EMPLOYER","OCCUPATION","INCOME_BAND","EMPLOYMENT_STATUS","ID_DOC_TYPE","ID_DOC_NUMBER","ID_DOC_EXPIRY","ID_ISSUING_COUNTRY","KYC_STATUS","KYC_REVIEWED_ON","KYC_RISK_RATING","PEP_FLAG","SANCTIONS_FLAG","AML_RISK_SCORE","SOURCE_OF_FUNDS","BRANCH_CODE","RELATIONSHIP_MGR_ID","ONBOARDED_ON","CHANNEL","SEGMENT","CREDIT_SCORE","PREFERRED_LANG","CONSENT_MARKETING","LAST_LOGIN_TS","STATUS","UPDATED_TS","CREATED_TS"'
start=$(date +%s)
./.state/gen-customers -rows "$ROWS" -day2 -day "$DAY" -changed "$CHANGED" -only-changed -out - 2>/dev/null |
	psql -c "COPY kyc.day_changes ($COLS) FROM STDIN WITH (FORMAT csv)"
psql -t -A <<SQL
UPDATE kyc.customer_profile p SET "CITY" = d."CITY", "STATE_CD" = d."STATE_CD", "BRANCH_CODE" = d."BRANCH_CODE",
  "SEGMENT" = d."SEGMENT", "STATUS" = d."STATUS", "UPDATED_TS" = d."UPDATED_TS"
FROM kyc.day_changes d WHERE p."CUSTOMER_ID" = d."CUSTOMER_ID";
DROP TABLE kyc.day_changes;
SELECT 'customers changed on $BD: ' || count(*) FROM kyc.customer_profile WHERE "UPDATED_TS" >= DATE '$BD';
SQL
echo "kyc-pg: day changes applied in $(( $(date +%s) - start ))s"
