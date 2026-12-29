#!/bin/sh
# One business day of the demo on this machine, from the sources to gold:
# the sources brought to the day, the day started in Artio Orchestra, then
# the four control files that release it. After the last file lands the day
# is Artio Orchestra's: each control file releases its ingestion, each
# ingestion the ETL that waits on it, and the estate moves between phases as
# the work that needs them completes. This script waits for it and prints
# every run.
#
#   ./day.sh <day> [customers]        e.g. ./day.sh 1, ./day.sh 2, ./day.sh 3
#
# customers is 100,000 unless given here or as ARTIO_DEMO_CUSTOMERS (scale.sh).
# Day 1 loads that many and keeps the count; later days take it from there, and
# refuse a different one, since the bank in Oracle and the lake is day 1's.
# RUNBOOK.md, "Larger runs", says what each size needs.
#
# Run setup.sh, estate.sh 1 and artio-orchestra/register.py first (GUIDE.md
# section 1). The business date is 2026-09-0<day>. Day 1 loads the customer
# profile afresh; a later day changes 1% of it. The feed is a fifth of the
# customer count, the stream a tenth; the guide's run used 10,000,000
# customers. The sources are produced in the shape today's contracts read:
# the profile with LOYALTY_TIER, the feed on its second copybook.
set -eu
D=$(cd "$(dirname "$0")" && pwd); cd "$D"
DAY=${1:?usage: day.sh <day> [customers]}
case $DAY in ''|*[!0-9]*|0) echo "day.sh: the day is a number from 1, not '$DAY'" >&2; exit 2 ;; esac
if [ -n "${2:-}" ]; then ARTIO_DEMO_CUSTOMERS=$2; fi
. "$D/scale.sh"; ROWS=$ARTIO_DEMO_CUSTOMERS
if [ "$DAY" != 1 ] && [ -n "$ARTIO_DEMO_LOADED" ] && [ "$ROWS" != "$ARTIO_DEMO_LOADED" ]; then
  echo "day.sh: day 1 loaded $ARTIO_DEMO_LOADED customers, so day $DAY is for $ARTIO_DEMO_LOADED too; to change the size, ./estate.sh purge and start again from day 1 with the new count" >&2; exit 2
fi
if [ "$DAY" != 1 ] && [ -z "$ARTIO_DEMO_LOADED" ]; then
  echo "day.sh: no day 1 since the last purge; run ./day.sh 1 first" >&2; exit 2
fi
BD=$(printf '2026-09-%02d' "$DAY"); stamp=$(echo "$BD" | tr -d -)
TXN=$((ROWS / 5)); EVENTS=$((ROWS / 10)); CHANGED=$((ROWS / 100))
LAND="$D/.state/landing"; DATA="$D/.state/data"; BIN="$D/.state/bin"
mkdir -p "$LAND" "$DATA" "$BIN"
. "$D/ports.sh"; PORT=$ARTIO_ORCHESTRA_PORT
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

curl -sf "http://127.0.0.1:$PORT/health/ready" >/dev/null || { echo "day.sh: Artio Orchestra is not up on :$PORT; run ./estate.sh 1 and artio-orchestra/register.py first" >&2; exit 2; }
# The generators setup.sh built (~/.artio/bin), or built here when they are
# not there (a machine set up before setup.sh built them).
mkdir -p "$BIN"
for g in gen-txn gen-events gen-customers; do
  if [ -x "$HOME/.artio/bin/$g" ]; then ln -sf "$HOME/.artio/bin/$g" "$BIN/$g"; else go build -o "$BIN/$g" "./$g"; fi
done

log "day $DAY ($BD): $ROWS customers, $TXN card transactions, $EVENTS events"
# The bank's core database, where the KYC profile lives (env.sh: oracle, or
# postgres for a run whose chosen databases leave Oracle out). oracle/ and
# postgres/ each hold the same three steps: load, a day's changes, the
# schema change.
CORE_DB=${ARTIO_CORE_DB:-$(cat "$D/.state/core-db" 2>/dev/null || echo oracle)}
# Phase 2 now, rather than waiting for estate-phase-2: the profile is loaded
# into the core database before its control file lands.
./estate.sh 2 >/dev/null
log "estate at phase 2 ($CORE_DB, Artio Keyring)"
if [ "$DAY" = 1 ]; then
  ./$CORE_DB/load.sh "$ROWS" | tail -2
  scale_keep "$ROWS"
  # Today's contract reads the table after its schema change.
  case $CORE_DB in
    oracle) has_tier=$(docker exec artio-src-oracle sh -c "echo \"select column_name from all_tab_columns where owner='KYC' and table_name='CUSTOMER_PROFILE' and column_name='LOYALTY_TIER';\" | sqlplus -s system/artio@localhost/FREEPDB1") ;;
    postgres) has_tier=$(docker exec artio-src-pg psql -tA -U artio -d sourcedb -c "select column_name from information_schema.columns where table_schema = 'kyc' and table_name = 'customer_profile' and column_name = 'LOYALTY_TIER'") ;;
  esac
  echo "$has_tier" | grep -q LOYALTY_TIER || ./$CORE_DB/day4-schema.sh | tail -1
else
  ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE=$BD ./$CORE_DB/day2.sh "$ROWS" "$CHANGED" | tail -1
fi

# The secrets the contracts refer to, from where the loaders wrote them.
./vault/seed.sh >/dev/null && log "vault seeded"

# The branch table, loaded once; the stream's window for the day.
./estate.sh up src-pg kafka >/dev/null
docker exec artio-src-pg psql -U artio -d sourcedb -tAc "select to_regclass('public.branch')" | grep -q branch ||
  docker exec -i artio-src-pg psql -q -U artio -d sourcedb < postgres/branches.sql
"$BIN/gen-events" -brokers "127.0.0.1:$ARTIO_KAFKA_PORT" -day "$DAY" -events "$EVENTS" -customers "$ROWS" 2>&1 | tail -1

# The feed and its control file: the data first, then the marker that says
# it is complete (with its count, size and digest, which the run reconciles).
"$BIN/gen-txn" -rows "$TXN" -customers "$ROWS" -cards "$TXN" -day "$DAY" -layout 2 \
  -data "$LAND/card_txn_$stamp.dat" -copybook "$DATA/card_txn_v2.cpy" -marker "$LAND/.card_txn_$stamp.ctl" 2>&1 | tail -1
# One customer and one card as the bank has them, for look.py's before and
# after: now, as the loaded file does not stay.
LOOK="$D/ehr/.venv/bin/python"
[ "$DAY" != 1 ] || (. "$D/env.sh"; "$LOOK" look.py source "$LAND/card_txn_$stamp.dat")

# Start the day, then release it.
api() {  # <method> <path>
  curl -sf -X "$1" "http://127.0.0.1:$PORT/projects/retail-banking$2" -H 'Content-Type: application/json' \
    -H 'X-Artio-Orchestra-Project-ID: retail-banking' -H "X-Artio-Orchestra-Operator-ID: ${USER:-operator}"
}
since=$(date -u +%Y-%m-%dT%H:%M:%S)
api POST /jobs/estate-phase-2/runs >/dev/null && log "estate-phase-2 requested"
# Each control file is written hidden (a leading dot, which no watch
# matches) and lands when its source is up for the day: the profile now; the
# card feed once this day's estate-phase-3 has brought Artio Custody up; the
# branch table and the stream once its estate-phase-4 has brought them up.
# A watch only waits for its file, and its estate dependency is satisfied by
# yesterday's phase too, so a file landed early runs against a stopped source.
ctl() { printf '{"business_date": "%s", "sender": "day.sh", "note": "%s"}\n' "$BD" "$2" > "$LAND/.$1_$BD.ctl"; }
ctl branch "branch master snapshot"
ctl customer_events "the day's window of retail.customer-events"
ctl customer_profile "the day's full KYC snapshot"
mv "$LAND/.customer_profile_$BD.ctl" "$LAND/customer_profile_$BD.ctl"
log "customer profile control file landed; the day is Artio Orchestra's"

# Wait for the day: every job's latest run since it started, landing the
# rest of the control files as their phases come up, until estate-phase-5
# succeeds or something fails.
PY="$D/../../artio-orchestra/.venv/bin/python"; [ -x "$PY" ] || PY=python3
"$PY" - "$PORT" "$since" "${DAY_TIMEOUT:-7200}" "$LAND" "$BD" "$stamp" <<'PY'
import json, os, sys, time, urllib.request
port, since, timeout, land, bd, stamp = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6]
release = {"estate-phase-3": [f"card_txn_{stamp}.ctl"],
           "estate-phase-4": [f"branch_{bd}.ctl", f"customer_events_{bd}.ctl"]}
H = {"X-Artio-Orchestra-Project-ID": "retail-banking", "X-Artio-Orchestra-Operator-ID": "day.sh"}
def get(path):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/projects/retail-banking{path}", headers=H)
    return json.load(urllib.request.urlopen(req, timeout=30))
# The day's jobs: reverse pipelines run on their own clock in phase 6 and
# are not part of the day.
jobs = [j["job_id"] for j in get("/jobs") if not j["job_id"].startswith("reverse-")]
shown, t0 = {}, time.time()
while True:
    latest = {}
    for r in get("/runs?limit=500"):
        if (r.get("started_at") or r.get("created_at") or "") < since:
            continue
        j = r.get("job_id")
        if j in jobs and (j not in latest or (r.get("started_at") or "") > (latest[j].get("started_at") or "")):
            latest[j] = r
    for j, r in sorted(latest.items(), key=lambda kv: kv[1].get("started_at") or ""):
        st = r.get("status")
        if shown.get(j) != st:
            shown[j] = st
            print(f"{time.strftime('%H:%M:%S')} {j:28} {st}", flush=True)
    for phase, files in list(release.items()):
        if latest.get(phase, {}).get("status") == "SUCCESS":
            for f in files:
                os.replace(os.path.join(land, "." + f), os.path.join(land, f))
                print(f"{time.strftime('%H:%M:%S')} {f} landed", flush=True)
            del release[phase]
    failed = [j for j, r in latest.items() if r.get("status") in ("FAILED", "TIMED_OUT", "CANCELLED", "LOST")]
    if failed:
        sys.exit(f"day failed: {', '.join(failed)} (logs: .state/artio-orchestra/agent-logs)")
    if latest.get("estate-phase-5", {}).get("status") == "SUCCESS":
        print("day complete"); break
    if time.time() - t0 > timeout:
        sys.exit("day not complete after %d s; still waiting on: %s" % (timeout, ", ".join(sorted(set(jobs) - {j for j, r in latest.items() if r.get("status") == "SUCCESS"}))))
    time.sleep(5)
PY
