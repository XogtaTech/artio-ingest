#!/bin/sh
# The EHR set's databases onboarded the way the product means them to be:
# each schema through the Onboard schema page, confirmed by someone who knows
# the data, registered in Artio Orchestra and run by it — once in full, then,
# after the source has changed, incrementally. No contract, context or job is
# written by hand; ui/onboard-journey.mjs is the person at the page.
#
#   ./ehr/onboard.sh <kind>...      sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb
#   ./ehr/onboard.sh all
#
# For each kind, in order:
#   1. its engine up, and its 18 tables loaded            (the source system)
#   2. the database added as an Artio Ingest connection   (the administrator)
#   3. Onboard schema: propose, review, confirm, generate,
#      Register in Orchestra, Run now                     (the data's owner)
#   4. a day of changes in the source                     (the source system)
#   5. Run now again: the incremental run                 (the data's owner)
#      (HANA and MongoDB, read through connectors, have no watermark: the
#      second run reads every row again, merged on the keys where a table has a
#      change column, the day's snapshot where it has none)
#   6. the runs and the lake checked against 1 and 4
# then the engine stopped, so the next one has the memory.
#
# Needs setup.sh, estate.sh 1 and artio-orchestra/register.py first; starts
# the authoring plane, Artio Custody (card numbers) and Artio Keyring (SSNs,
# each sealed under its person's own key).
# Screenshots and each run's results land in evidence/onboard/<kind>/.
#
# ARTIO_DATASET=bank does the same for the bank set (bank/onboard.sh): 16
# debit-bank tables a kind, evidence in evidence/onboard-bank/<kind>/.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); cd "$D"
SET=${ARTIO_DATASET:-ehr}; export ARTIO_DATASET=$SET
PY="$D/ehr/.venv/bin/python"
[ -x "$PY" ] || { echo "onboard.sh: the EHR environment is missing; run ./setup.sh" >&2; exit 2; }
[ $# -gt 0 ] || { sed -n 2,26p "$0" >&2; exit 2; }
every=0; [ "$1" = all ] && { every=1; set -- sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb; }
for k in "$@"; do case $k in sqlite|postgres|mysql|mariadb|oracle|sqlserver|db2|sybase|hana|mongodb) ;;
  *) echo "onboard.sh: $k is not a database kind (files are not onboarded by schema)" >&2; exit 2 ;; esac; done
# A kind this machine cannot run is said before anything starts: under `all`
# it is left out with the reason, named on its own it is refused. Without
# this, Db2 on an artio-extract with no Db2 driver waited out its hour-long
# proposal before failing.
kinds=""; skipped=""
for k in "$@"; do
  why=""
  case $k in
    db2) "$HOME/.artio/bin/artio-extract" sql -driver db2 -dsn x -from-table t -out /dev/null 2>&1 | grep -q 'db2sql' &&
           why="this artio-extract has no Db2 driver; ARTIO_WITH_DB2=1 ./setup.sh fetches IBM's driver (under IBM's licence) and builds with it" ;;
    hana) { [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; } || [ "${ARTIO_HANA_ON_ARM:-0}" = 1 ] ||
           why="SAP HANA express runs only on an x86-64 Linux host" ;;
  esac
  if [ -n "$why" ]; then
    [ "$every" = 1 ] || { echo "onboard.sh: $k: $why" >&2; exit 2; }
    echo "onboard.sh: leaving out $k: $why" >&2; skipped="$skipped $k:skipped"; continue
  fi
  kinds="$kinds $k"
done
set -- $kinds
. "$D/ports.sh"
curl -sf "http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/health/ready" >/dev/null ||
  { echo "onboard.sh: Artio Orchestra is not up; run ./estate.sh 1 and artio-orchestra/register.py first" >&2; exit 2; }
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }
journey() {  # <onboard|rerun> <kind> <name>: the UI journey, its log shown, its result kept
  rc=0
  # Db2's image is amd64 only: on Apple silicon it is emulated, and reading
  # its catalog and sampling 18 tables can take most of an hour on a busy Mac.
  case $2 in db2) t=${JOURNEY_PROPOSE_TIMEOUT:-3600} ;; *) t=${JOURNEY_PROPOSE_TIMEOUT:-600} ;; esac
  ARTIO_INGEST_UI="http://127.0.0.1:$ARTIO_INGEST_UI_PORT/" ARTIO_INGEST_API="http://127.0.0.1:$ARTIO_INGEST_API_PORT" \
    JOURNEY_PROPOSE_TIMEOUT=$t node ui/onboard-journey.mjs "$1" ".state/$SET/spec-$2.json" "$out/$3" > "$out/$3.log" 2>&1 || rc=$?
  grep -v '^{' "$out/$3.log" || true
  tail -1 "$out/$3.log" > "$out/$3.json"
  return $rc
}

./estate.sh up authoring custody keyring >/dev/null && log "authoring plane, Artio Custody and Artio Keyring up"
if [ "$SET" = ehr ]; then EV="$D/evidence/onboard"; else EV="$D/evidence/onboard-$SET"; fi; mkdir -p "$EV"
status=0; summary=""
for kind in "$@"; do
  case $kind in postgres) engine=src-pg ;; sqlserver) engine=mssql ;; sqlite) engine=- ;; *) engine=$kind ;; esac
  out="$EV/$kind"; rm -rf "$out"; mkdir -p "$out"
  log "== $SET $kind"
  if [ "$engine" != - ]; then ./estate.sh up "$engine" >/dev/null && log "$engine up"; fi
  ok=1
  "$PY" ehr/ehr.py data "$kind" && "$PY" ehr/ehr.py connect "$kind" && "$PY" ehr/ehr.py spec "$kind" || ok=0
  if [ $ok = 1 ]; then
    log "onboarding $kind through the UI"
    # Each step's own exit status decides: a pipe into tee would report tee's.
    if journey onboard "$kind" first; then
      "$PY" ehr/ehr.py change "$kind"
      log "running $kind again after the change"
      if journey rerun "$kind" second; then
        "$PY" ehr/ehr.py check "$kind" "$out/first.json" "$out/second.json" > "$out/check.txt" 2>&1 || ok=0
        cat "$out/check.txt"
      else ok=0; fi
    else ok=0; fi
  fi
  [ $ok = 1 ] && summary="$summary $kind:passed" || { summary="$summary $kind:FAILED"; status=1; }
  # The branch Postgres is the banking day's too; the others are only ours.
  if [ "$engine" != - ] && [ "$engine" != src-pg ]; then ./estate.sh down "$engine"; fi
done
log "$SET onboarded:$summary$skipped"
exit $status
