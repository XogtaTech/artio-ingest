#!/bin/sh
# The whole demo, start to finish, with no questions after it starts.
#
#   ./run-all.sh [options]
#
#   --accept-db2-licence   build artio-extract with IBM's Db2 driver, which
#                          means accepting IBM's licence for it; without this
#                          the Db2 source kind is left out (and said so)
#   --sources KINDS        the database kinds the EHR and bank sets onboard,
#                          comma-separated: sqlite postgres mysql mariadb
#                          oracle sqlserver db2 sybase hana mongodb; all (the
#                          default: every kind this machine can run) or none
#                          (skip both sets). Fewer kinds is a smaller download
#                          and a shorter run: each kind's database image is
#                          pulled only when that kind is onboarded.
#                          The bank's own customer profile lives in Oracle
#                          when oracle is among them (as with all), and in
#                          Postgres otherwise, so a list without oracle does
#                          not download Oracle at all.
#   --sets SETS            which onboarding sets run on those databases,
#                          comma-separated: ehr bank (the default: both), or
#                          none. Each set onboards every chosen database
#                          through the UI; the bank set is the quicker
#   --with-hadoop-dr       add DR's Kerberized Hadoop and Hive leg (an image
#                          built here, about 0.7 GB); without it DR is the
#                          lake replicated to the second catalog
#   --customers N          the bank's size (100000; 10000 is a quicker day)
#   --days N               business days to run (2; 1 is the first load only)
#   --keep                 do not purge first: continue the estate as it is
#   --stop-after           bring the estate to phase 0 when done (by default
#                          it is left at phase 1: Artio Orchestra, the lake,
#                          metrics, lineage and every console, up to look at)
#
# The shortest run that still shows every part: one database, one set, one
# day, a smaller bank:
#
#   ./run-all.sh --sources postgres --sets bank --days 1 --customers 10000
#
# Every choice is one of these flags, made here: the steps after this take
# none, and a choice that cannot be honoured (an unknown kind, db2 without the
# licence, hana where it cannot run) is refused here rather than half way in.
# The banking day's own sources (Oracle, Postgres, Kafka, the mainframe feed)
# always run: they are the demo. They are RUNBOOK.md's "From nothing" sequence: setup.sh (ports, tools,
# environments), a purge, estate phase 1 and register.py, the business days,
# key management (keys/keys.sh: a key rotation in Artio Custody, a GDPR
# erasure and a KEK rotation in Artio Keyring), the EHR and bank sets
# onboarded through the UI, Artio DR, and the evidence.
# Each step's output goes to .run-all/<step>.log (outside .state, which the
# purge empties); the end is a summary
# of every step, and the exit status is 0 only if every step passed.
#
# Setup, the purge, phase 1 and register.py are the ground the rest stands
# on: the first of those to fail ends the run. After them each stage runs
# whatever the one before it did, so one source kind failing still shows how
# the rest went.
set -u
cd "$(dirname "$0")" || exit 1
D=$(pwd)
DB2=0; CUSTOMERS=100000; DAYS=2; PURGE=1; STOP=0; SOURCES=all; HADOOP=0; SETS=ehr,bank
while [ $# -gt 0 ]; do
  case $1 in
    --accept-db2-licence) DB2=1 ;;
    --sources) [ $# -ge 2 ] || { echo "run-all.sh: --sources needs a list (or all, or none)" >&2; exit 2; }; SOURCES=$2; shift ;;
    --sets) [ $# -ge 2 ] || { echo "run-all.sh: --sets needs a list (ehr, bank, or none)" >&2; exit 2; }; SETS=$2; shift ;;
    --customers) [ $# -ge 2 ] || { echo "run-all.sh: --customers needs a number" >&2; exit 2; }; CUSTOMERS=$2; shift ;;
    --days) [ $# -ge 2 ] || { echo "run-all.sh: --days needs a number" >&2; exit 2; }; DAYS=$2; shift ;;
    --keep) PURGE=0 ;;
    --with-hadoop-dr) HADOOP=1 ;;
    --stop-after) STOP=1 ;;
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "run-all.sh: unknown option $1 (--help lists them)" >&2; exit 2 ;;
  esac
  shift
done
case $CUSTOMERS in ''|*[!0-9]*) echo "run-all.sh: --customers takes a number" >&2; exit 2 ;; esac
case $DAYS in ''|*[!0-9]*|0) echo "run-all.sh: --days takes a number from 1" >&2; exit 2 ;; esac
SETS=$(echo "$SETS" | tr ',' ' ')
for s in $SETS; do
  case $s in ehr|bank) ;; none) [ "$SETS" = none ] || { echo "run-all.sh: --sets: none goes alone" >&2; exit 2; } ;;
    *) echo "run-all.sh: --sets: $s is not a set (ehr, bank, or none)" >&2; exit 2 ;; esac
done
[ "$SOURCES" = none ] && SETS=none
KINDS="sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb"
case $SOURCES in
  all|none) ;;
  *) SOURCES=$(echo "$SOURCES" | tr ',' ' ')
     for k in $SOURCES; do
       case " $KINDS " in *" $k "*) ;; *) echo "run-all.sh: --sources: $k is not a database kind ($KINDS)" >&2; exit 2 ;; esac
       if [ "$k" = db2 ] && [ $DB2 = 0 ]; then
         echo "run-all.sh: --sources names db2, which needs IBM's driver: add --accept-db2-licence (its licence is IBM's), or leave db2 out" >&2; exit 2
       fi
       if [ "$k" = hana ] && ! { [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; } && [ "${ARTIO_HANA_ON_ARM:-0}" != 1 ]; then
         echo "run-all.sh: --sources names hana, which runs only on an x86-64 Linux host (this is $(uname -s) $(uname -m)); leave it out" >&2; exit 2
       fi
     done ;;
esac

# Db2 and Sybase ASE are published for x86-64 only. Where Docker is not and has
# no emulation (Docker Desktop has it, Colima only when it is set up), they are left
# out of all, and refused by name.
if [ "$SETS" != none ] && [ "$(docker version -f '{{.Server.Arch}}' 2>/dev/null)" != amd64 ]; then
  case " $SOURCES " in *" all "*|*" db2 "*|*" sybase "*)
    if ! docker run --rm --platform linux/amd64 busybox:1.37 true >/dev/null 2>&1; then
      how="Docker here runs no x86-64 images, and db2 and sybase have no others. To add them, once on the host: docker run --privileged --rm tonistiigi/binfmt --install amd64"
      [ "$SOURCES" = all ] || { echo "run-all.sh: $how; or leave them out" >&2; exit 2; }
      echo "run-all: $how. Left out of this run."
      SOURCES="sqlite postgres mysql mariadb oracle sqlserver mongodb"
    fi ;;
  esac
fi

# The bank's core database: Oracle when it is among the chosen databases.
case " $SOURCES " in " all "|*" oracle "*) CORE_DB=oracle ;; *) CORE_DB=postgres ;; esac

L="$D/.run-all"; rm -rf "$L"; mkdir -p "$L"
results=""; failed=0
stamp() { date +%H:%M:%S; }
about() {  # <step>: what it does, for whoever watches
  case $1 in
    setup) echo "checks this machine and prepares the consoles" ;;
    purge) echo "clears what an earlier run left" ;;
    phase-1) echo "starts Artio Orchestra, the lake, metrics and lineage; downloads their images the first time" ;;
    register) echo "registers the bank's jobs in Artio Orchestra" ;;
    day-1) echo "loads the bank's customers, card payments, branches and events, protected before they are written; then the ETL" ;;
    day-*) echo "a day of changes, loaded incrementally" ;;
    keys) echo "rotates the card-number key, erases customer ${ARTIO_DEMO_ERASE:-97}, rotates the key over all customers' keys" ;;
    ehr|bank) echo "onboards a whole database through the authoring console, and loads it twice" ;;
    dr) echo "replicates the lake to a second catalog" ;;
    evidence) echo "photographs the consoles, the metrics and the lineage" ;;
    consoles) echo "leaves the consoles up to look at" ;;
    runs) echo "asks Artio Orchestra whether any run failed" ;;
    stop) echo "stops the estate" ;;
  esac
}
# now_at <log>: its last line that says something to a person. Docker's own lines
# of a download, one for each layer, become one word.
now_at() {
  tr -d '\r\033' < "$1" 2>/dev/null | sed 's/^[[:space:]]*//; s/^\[[0-9]*m//' | grep -aviE '^$|^\{|warning|notice|^Container ' | tail -1 |
    sed -E 's/^[0-9a-f]{12}:? .*/downloading images/; s/^(Image .* Pulling|Digest: |Status: |Unable to find image|[^ ]*: Pulling from).*/downloading images/; s/^up ([a-z-]+)$/\1 is up; next part/' | cut -c1-90
}
step() {  # <name> <command...>: run it, log it, record how it went
  name=$1; shift
  printf '%s %-10s %s\n' "$(stamp)" "$name" "$(about "$name")"
  start=$(date +%s)
  "$@" > "$L/$name.log" 2>&1 < /dev/null &
  pid=$!
  # A line each half minute: a first run downloads for minutes, and silence looks like a hang.
  ( n=0; while sleep 1; do n=$((n + 1)); [ $((n % 30)) = 0 ] || continue; printf '         %4ss    %s\n' "$n" "$(now_at "$L/$name.log")"; done ) &
  tick=$!
  wait $pid; rc=$?
  kill $tick 2>/dev/null; wait $tick 2>/dev/null
  secs=$(( $(date +%s) - start ))
  printf '%s %-10s ' "$(stamp)" "$name"
  if [ $rc = 0 ]; then echo "passed (${secs}s)"; results="$results
  $name: passed (${secs}s)"
  else echo "FAILED, rc=$rc (${secs}s); log: $L/$name.log"; tail -5 "$L/$name.log" | sed 's/^/    /'
    results="$results
  $name: FAILED rc=$rc, $L/$name.log"; failed=1; fi
  return $rc
}
ground() { step "$@" || { summary; exit 1; }; }
summary() {
  echo
  echo "== run-all summary$results"
  k=$(grep -h '^keys:' "$L/keys.log" 2>/dev/null | tail -1)
  [ -z "$k" ] || echo "  $k"
  for set in ehr bank; do
    s=$(grep -h "$set onboarded:" "$L/$set.log" 2>/dev/null | tail -1 | sed 's/^[0-9:]* //')
    [ -z "$s" ] || echo "  $s"
  done
  if [ -f .state/ports.env ]; then
    . ./.state/ports.env
    echo "  consoles: authoring http://localhost:$ARTIO_INGEST_UI_PORT  orchestra http://localhost:$ARTIO_ORCHESTRA_UI_PORT (project: retail-banking)  etl http://localhost:$ARTIO_ETL_UI_PORT  grafana http://localhost:$ARTIO_GRAFANA_PORT  lineage http://localhost:$ARTIO_MARQUEZ_WEB_PORT"
  fi
  [ "$failed" = 0 ] && echo "  every step passed" || echo "  some steps FAILED; each one's log is named above"
}

echo "run-all: $CUSTOMERS customers, $DAYS business day(s), the bank's core on $CORE_DB, sources: $SOURCES, sets: $SETS, Hadoop DR $( [ $HADOOP = 1 ] && echo on || echo off ), Db2 $( [ $DB2 = 1 ] && echo 'with IBM driver (licence accepted)' || echo 'left out' ), $( [ $PURGE = 1 ] && echo 'from nothing' || echo 'continuing' )"
export ARTIO_DEMO_CUSTOMERS=$CUSTOMERS
# The reverse pipelines need the settlement database and both vaults (estate
# phase 6), which this run does not leave up: on their clock they would fail every ten
# minutes. Run now only; ./estate.sh 6 and register.py put them on it.
export ARTIO_REVERSE_CRON=
# The disk this run needs is what it has still to pull, for what was chosen,
# plus room for the data: images already in Docker cost nothing. Sizes are the
# images as unpacked (GB), measured on the run that pulled them all. setup.sh
# holds the run to it (ARTIO_MIN_DOCKER_DISK_GB).
need_gb() {
  set -- "versity/versitygw:v1.11.0 0.1" "apache/iceberg-rest-fixture:latest 0.8" "apache/kafka:4.3.2 0.7" \
    "grafana/grafana:11.5.2 0.7" "grafana/tempo:2.7.1 0.2" "prom/prometheus:v3.2.1 0.4" "prom/pushgateway:v1.11.0 0.1" \
    "otel/opentelemetry-collector-contrib:0.121.0 0.4" "marquezproject/marquez:0.51.1 0.9" "marquezproject/marquez-web:0.51.1 1.4" \
    "postgres:16-alpine 0.4" "postgres:17-alpine 0.4" "postgres:17 0.7" "hashicorp/vault:latest 0.8" "golang:1.26-alpine 0.4"
  [ "$CORE_DB" = oracle ] && set -- "$@" "gvenzl/oracle-free:slim 2.9"
  [ "$HADOOP" = 1 ] && set -- "$@" "artio-dr-secure-hadoop:3.4.1 2.1"
  # The chosen databases are pulled only when a set onboards them.
  [ "$SETS" = none ] || for k in $( [ "$SOURCES" = all ] && echo "$KINDS" || echo "$SOURCES" ); do
    case $k in
      mysql) set -- "$@" "mysql:8.4 1.1" ;; mariadb) set -- "$@" "mariadb:11.4 0.5" ;;
      sqlserver) set -- "$@" "mcr.microsoft.com/azure-sql-edge:latest 2.3" ;; oracle) set -- "$@" "gvenzl/oracle-free:slim 2.9" ;;
      db2) [ $DB2 = 1 ] && set -- "$@" "icr.io/db2_community/db2:latest 5.4" ;; sybase) set -- "$@" "datagrip/sybase:16.0 9.3" ;;
      hana) { [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ]; } && set -- "$@" "saplabs/hanaexpress:latest 6.4" ;; mongodb) set -- "$@" "mongo:8.0 1.3" ;;
    esac
  done
  for e in "$@"; do docker image inspect "${e% *}" >/dev/null 2>&1 || echo "${e#* }"; done |
    awk '{s += $1} END {printf "%d\n", s + 6.5}'   # + the engines' data, the lake and logs
}
ARTIO_MIN_DOCKER_DISK_GB=$(need_gb); export ARTIO_MIN_DOCKER_DISK_GB
if [ $DB2 = 1 ]; then ground setup env ARTIO_WITH_DB2=1 ./setup.sh; else ground setup ./setup.sh; fi
[ $PURGE = 1 ] && ground purge ./estate.sh purge
# Recorded for every later step and every job Artio Orchestra runs (env.sh
# reads it): after the purge, which empties .state.
mkdir -p .state && echo "$CORE_DB" > .state/core-db
ground phase-1 ./estate.sh 1
ground register ../../../artio-orchestra/.venv/bin/python artio-orchestra/register.py
# Key management after the first day, on the data that day loaded: the
# card-number key rotated, one customer erased by destroying their key, and the
# KEK over every customer's key rotated (keys/keys.sh). The days after run on
# the new keys.
d=1; while [ $d -le "$DAYS" ]; do
  step "day-$d" ./day.sh "$d"
  [ $d = 1 ] && step keys ./keys/keys.sh
  d=$((d + 1))
done
for set in ehr bank; do
  case " $SETS " in
    *" $set "*) step $set ./$set/onboard.sh $SOURCES ;;
    *) results="$results
  $set: skipped (not among --sets $SETS)" ;;
  esac
done
if [ $HADOOP = 1 ]; then step dr ./dr/dr.sh all; else step dr ./dr/dr.sh iceberg; fi
# The banking day's tables, not every table the EHR and bank sets made: two
# screenshots each, and those sets have hundreds.
step evidence sh -c 'ehr/.venv/bin/python artio-orchestra/console.py evidence/artio-orchestra &&
  ehr/.venv/bin/python evidence.py observability evidence/observability &&
  ehr/.venv/bin/python evidence.py lineage evidence/lineage raw.customer_profile raw.card_txn raw.branch raw.customer_event silver.customer_dim gold.customer_txn_summary gold.branch_performance gold.digital_engagement'
step runs ehr/.venv/bin/python look.py failed
if [ $STOP = 1 ]; then step stop ./estate.sh 0; else step consoles ./estate.sh 1; fi
summary
if [ -f .state/look.json ]; then echo; ehr/.venv/bin/python look.py show || failed=1; fi
exit $failed
