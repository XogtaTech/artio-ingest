#!/bin/sh
# One business day of a scale run: the sources brought to the day, then the
# four control files that release it. After the last file lands the day is
# Artio Orchestra's: each control file releases its ingestion here, each ingestion the
# ETL that waits on it in GKE.
#
#   scale-gcp/day.sh <customers> <business_date> <day>     e.g. 50000000 2026-09-01 1
#
# Day 1 loads the profile afresh; a later day changes 1% of it. The feed is a
# fifth of the customer count, as it was at 10M (2M transactions a day); the
# stream a tenth; the branch table is what it is. The profile's control file
# lands last, so the smaller ingestions are not queued behind it.
set -eu
H=$(cd "$(dirname "$0")" && pwd); DEMO=$(cd "$H/.." && pwd)
ROWS=${1:?customers}; BD=${2:?business_date}; DAY=${3:?day}
TXN=${TXN_ROWS:-$((ROWS / 5))}; EVENTS=${EVENTS:-$((ROWS / 10))}
LAND="$H/.state/landing"; DATA="$H/.state/data"; ST="$H/.state"
mkdir -p "$LAND" "$DATA" "$ST/bin"
stamp=$(echo "$BD" | tr -d -)
log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" | tee -a "$ST/days.log"; }

for g in gen-txn gen-events; do (cd "$DEMO" && go build -o "$ST/bin/$g" "./$g"); done

log "day $DAY ($BD): $ROWS customers, $TXN transactions, $EVENTS events"
# Day 1 reuses a table already loaded to exactly this size and not yet
# changed by any day (a load is 8 minutes at 50M, 17 at 100M).
loaded=$(docker exec artio-src-kyc psql -U kyc -d kyc -tA -c \
	"SELECT count(*) || '/' || count(*) FILTER (WHERE \"UPDATED_TS\" >= DATE '2026-09-01') FROM kyc.customer_profile" 2>/dev/null || echo none)
if [ "$DAY" = 1 ] && [ "$loaded" = "$ROWS/0" ]; then
	log "profile already holds $ROWS unchanged customers; not reloaded"
elif [ "$DAY" = 1 ]; then
	sh "$H/kyc-pg/load.sh" "$ROWS" "${KYC_WORKERS:-8}" | tee -a "$ST/days.log"
else
	sh "$H/kyc-pg/day-changes.sh" "$ROWS" "$((ROWS / 100))" "$BD" | tee -a "$ST/days.log"
fi

# The feed and its control file: the data first, then the marker that says
# it is complete (with its count, size and digest, which the run reconciles).
"$ST/bin/gen-txn" -rows "$TXN" -customers "$ROWS" -cards "$((ROWS / 5))" -day "$DAY" -layout 2 \
	-data "$LAND/card_txn_$stamp.dat" -copybook "$DATA/card_txn_v2.cpy" -marker "$LAND/.card_txn_$stamp.ctl" 2>&1 | tee -a "$ST/days.log"

# The day's window of the stream.
"$ST/bin/gen-events" -day "$DAY" -events "$EVENTS" -customers "$ROWS" 2>&1 | tee -a "$ST/days.log"

ctl() { printf '{"business_date": "%s", "sender": "scale-gcp/day.sh", "note": "%s"}\n' "$BD" "$2" >"$LAND/.$1_$BD.ctl"; mv "$LAND/.$1_$BD.ctl" "$LAND/$1_$BD.ctl"; }
mv "$LAND/.card_txn_$stamp.ctl" "$LAND/card_txn_$stamp.ctl"
ctl branch "branch master snapshot"
ctl customer_events "the day's window of retail.customer-events"
ctl customer_profile "the day's full KYC snapshot"
log "day $DAY ($BD): control files landed; the day is Artio Orchestra's"
