#!/bin/sh
# The KYC customer profile in Postgres, at scale: the 50M and 100M runs.
#
# Oracle Database Free, the source of the 10M runs, caps user data at 12 GB,
# and the profile is about 420 bytes a row, so 50M rows do not fit. This is the
# same table: the same 50 columns under the same upper-case names (quoted, so
# the contract's field names and every pipeline downstream are unchanged), the
# same generator, the same deterministic rows.
#
#   scale-gcp/kyc-pg/load.sh <rows> [workers]      e.g. 50000000 8
#
# Rows go from the generator straight into COPY, one stream per worker over a
# disjoint id range, so no CSV is ever written to disk. The primary key is
# built after the load. The container keeps its data in the volume
# artio-kyc-pg; `docker rm -v artio-src-kyc` and the volume are the teardown.
#
# The source runs with fsync off. It is a generated source, rebuilt from the
# generator whenever it is lost, and not the system under test.
set -eu
cd "$(dirname "$0")"
H=$(pwd); DEMO=$(cd ../.. && pwd)
ROWS=${1:?rows}; WORKERS=${2:-8}
ST="$H/.state"; mkdir -p "$ST"; chmod 700 "$ST"
PORT=${KYC_PG_PORT:-55432}

if [ ! -f "$ST/kyc.env" ]; then
	(umask 077; printf 'KYC_PG_PASSWORD=%s\n' "$(openssl rand -hex 12)" >"$ST/kyc.env")
fi
. "$ST/kyc.env"
(umask 077; printf 'KYC_DSN=postgres://kyc:%s@127.0.0.1:%s/kyc?sslmode=disable\n' "$KYC_PG_PASSWORD" "$PORT" >"$ST/kyc-dsn.env")

if ! docker inspect artio-src-kyc >/dev/null 2>&1; then
	docker volume create artio-kyc-pg >/dev/null
	docker run -d --name artio-src-kyc -p "$PORT:5432" --shm-size 2g \
		-e POSTGRES_USER=kyc -e POSTGRES_PASSWORD="$KYC_PG_PASSWORD" -e POSTGRES_DB=kyc \
		-v artio-kyc-pg:/var/lib/postgresql/data postgres:17 \
		-c shared_buffers=2GB -c maintenance_work_mem=2GB -c max_wal_size=32GB \
		-c fsync=off -c synchronous_commit=off -c full_page_writes=off \
		-c max_parallel_maintenance_workers=4 -c work_mem=64MB >/dev/null
else
	docker start artio-src-kyc >/dev/null
fi
for _ in $(seq 1 60); do docker exec artio-src-kyc pg_isready -U kyc -d kyc -q 2>/dev/null && break; sleep 1; done
psql() { docker exec -i artio-src-kyc psql -v ON_ERROR_STOP=1 -q -U kyc -d kyc "$@"; }

psql <<'SQL'
DROP SCHEMA IF EXISTS kyc CASCADE;
CREATE SCHEMA kyc;
-- UNLOGGED while loading; set LOGGED after, so a crash mid-load is a reload.
CREATE UNLOGGED TABLE kyc.customer_profile (
  "CUSTOMER_ID" bigint NOT NULL, "CUST_TYPE" varchar(12), "TITLE" varchar(6),
  "FIRST_NAME" varchar(40), "MIDDLE_NAME" varchar(40), "LAST_NAME" varchar(40),
  "SUFFIX" varchar(6), "GENDER" char(1), "DOB" date, "SSN" varchar(9),
  "NATIONALITY" char(2), "MARITAL_STATUS" varchar(10), "EMAIL" varchar(80),
  "PHONE_MOBILE" varchar(10), "PHONE_HOME" varchar(10), "PHONE_WORK" varchar(10),
  "ADDR_LINE1" varchar(60), "ADDR_LINE2" varchar(20), "CITY" varchar(40),
  "STATE_CD" char(2), "POSTAL_CD" varchar(7), "COUNTRY_CD" char(2),
  "RESIDENCE_SINCE" date, "EMPLOYER" varchar(60), "OCCUPATION" varchar(30),
  "INCOME_BAND" varchar(10), "EMPLOYMENT_STATUS" varchar(15), "ID_DOC_TYPE" varchar(16),
  "ID_DOC_NUMBER" varchar(12), "ID_DOC_EXPIRY" date, "ID_ISSUING_COUNTRY" char(2),
  "KYC_STATUS" varchar(10), "KYC_REVIEWED_ON" date, "KYC_RISK_RATING" varchar(6),
  "PEP_FLAG" char(1), "SANCTIONS_FLAG" char(1), "AML_RISK_SCORE" smallint,
  "SOURCE_OF_FUNDS" varchar(12), "BRANCH_CODE" varchar(5), "RELATIONSHIP_MGR_ID" varchar(6),
  "ONBOARDED_ON" date, "CHANNEL" varchar(8), "SEGMENT" varchar(10), "CREDIT_SCORE" smallint,
  "PREFERRED_LANG" char(2), "CONSENT_MARKETING" char(1), "LAST_LOGIN_TS" timestamp,
  "STATUS" varchar(8), "UPDATED_TS" timestamp, "CREATED_TS" timestamp,
  -- The shape the Oracle table had after its day-4 change: LOYALTY_TIER,
  -- derived from the credit score, computed as each row is copied in rather
  -- than by an UPDATE that would rewrite 100M rows afterwards.
  "LOYALTY_TIER" varchar(10) GENERATED ALWAYS AS (CASE WHEN "CREDIT_SCORE" >= 800 THEN 'PLATINUM'
    WHEN "CREDIT_SCORE" >= 700 THEN 'GOLD' WHEN "CREDIT_SCORE" >= 600 THEN 'SILVER' ELSE 'BLUE' END) STORED
);
SQL

# The generator writes the 50 original columns; COPY names them, and the
# generated column fills itself.
COLS='"CUSTOMER_ID","CUST_TYPE","TITLE","FIRST_NAME","MIDDLE_NAME","LAST_NAME","SUFFIX","GENDER","DOB","SSN","NATIONALITY","MARITAL_STATUS","EMAIL","PHONE_MOBILE","PHONE_HOME","PHONE_WORK","ADDR_LINE1","ADDR_LINE2","CITY","STATE_CD","POSTAL_CD","COUNTRY_CD","RESIDENCE_SINCE","EMPLOYER","OCCUPATION","INCOME_BAND","EMPLOYMENT_STATUS","ID_DOC_TYPE","ID_DOC_NUMBER","ID_DOC_EXPIRY","ID_ISSUING_COUNTRY","KYC_STATUS","KYC_REVIEWED_ON","KYC_RISK_RATING","PEP_FLAG","SANCTIONS_FLAG","AML_RISK_SCORE","SOURCE_OF_FUNDS","BRANCH_CODE","RELATIONSHIP_MGR_ID","ONBOARDED_ON","CHANNEL","SEGMENT","CREDIT_SCORE","PREFERRED_LANG","CONSENT_MARKETING","LAST_LOGIN_TS","STATUS","UPDATED_TS","CREATED_TS"'
(cd "$DEMO" && go build -o "$ST/gen-customers" ./gen-customers)
start=$(date +%s)
per=$(( (ROWS + WORKERS - 1) / WORKERS ))
w=0; pids=""
while [ "$w" -lt "$WORKERS" ]; do
	off=$((w * per)); n=$per
	[ $((off + n)) -gt "$ROWS" ] && n=$((ROWS - off))
	if [ "$n" -gt 0 ]; then
		( "$ST/gen-customers" -rows "$n" -offset "$off" -out - 2>/dev/null |
			psql -c "COPY kyc.customer_profile ($COLS) FROM STDIN WITH (FORMAT csv)" ) &
		pids="$pids $!"
	fi
	w=$((w + 1))
done
fail=0
for p in $pids; do wait "$p" || fail=1; done
[ "$fail" -eq 0 ] || { echo "kyc-pg: a loader failed" >&2; exit 1; }
echo "kyc-pg: $ROWS rows copied in $(( $(date +%s) - start ))s; building the key"

psql <<'SQL'
-- Retired on day 4; dropping a column is a catalog change, not a rewrite.
ALTER TABLE kyc.customer_profile DROP COLUMN "PREFERRED_LANG";
ALTER TABLE kyc.customer_profile SET LOGGED;
ALTER TABLE kyc.customer_profile ADD PRIMARY KEY ("CUSTOMER_ID");
ANALYZE kyc.customer_profile;
SQL
psql -t -A -c "SELECT 'rows ' || count(*) || ', ' || pg_size_pretty(pg_total_relation_size('kyc.customer_profile')) FROM kyc.customer_profile"
echo "kyc-pg: done in $(( $(date +%s) - start ))s; DSN in $ST/kyc-dsn.env"
