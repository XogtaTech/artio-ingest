#!/bin/sh
# The EHR set: 18 EMR tables in each of 16 source kinds, run as Artio
# Orchestra jobs into bank-lake, for whichever kinds you want to test.
#
#   ./ehr/ehr.sh --list                       the kinds, and the engine each needs
#   ./ehr/ehr.sh postgres oracle csv          those kinds (18 pipelines each)
#   ./ehr/ehr.sh all                          all 16: 288 pipelines
#
# Needs ./setup.sh, ./estate.sh 1 and artio-orchestra/register.py first, and,
# for db2, ARTIO_WITH_DB2=1 ./setup.sh (IBM's Db2 driver). Each engine is
# started as its kinds come up and stopped after, one heavy engine at a time,
# so the set fits the 8 GB the rest of the demo needs (HANA alone wants
# about 8 GB: a 12 GB Linux box, or a Docker VM given 16). EHR_ROWS rows a table
# (2,000 by default); EHR_PARALLEL pipelines at once (4).
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); cd "$D"
PY="$D/ehr/.venv/bin/python"
[ -x "$PY" ] || { echo "ehr.sh: the EHR environment is missing; run ./setup.sh" >&2; exit 2; }
if [ "${1:-}" = "--list" ] || [ "${1:-}" = "-l" ]; then exec "$PY" ehr/ehr.py list; fi
[ $# -gt 0 ] || { sed -n 2,14p "$0" >&2; exit 2; }
[ "$1" = all ] && set -- csv jsonl parquet avro fixed ebcdic sqlite postgres mysql mariadb oracle sqlserver db2 sybase hana mongodb
"$PY" ehr/ehr.py list >/dev/null   # refuses an unknown kind before anything starts
"$PY" ehr/ehr.py contracts "$@" >/dev/null
. "$D/ports.sh"
curl -sf "http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/health/ready" >/dev/null ||
  { echo "ehr.sh: Artio Orchestra is not up; run ./estate.sh 1 and artio-orchestra/register.py first" >&2; exit 2; }
case " $* " in *" db2 "*)
  "$HOME/.artio/bin/artio-extract" sql -driver db2 -dsn x -from-table t -out /dev/null 2>&1 | grep -q 'db2sql' &&
    { echo "ehr.sh: this artio-extract has no Db2 driver; run ARTIO_WITH_DB2=1 ./setup.sh" >&2; exit 2; } ;;
esac
case " $* " in *" hana "*)
  "$HOME/.artio/bin/artio-extract" connect -kinds 2>/dev/null | grep -q '"kind":"hana"' ||
    { echo "ehr.sh: this artio-extract has no HANA connector; run ./setup.sh" >&2; exit 2; } ;;
esac
# MongoDB's connector is a program of its own in ~/.artio/connectors, which
# artio-extract lists only when it is there.
case " $* " in *" mongodb "*)
  "$HOME/.artio/bin/artio-extract" connect -kinds 2>/dev/null | grep -q '"kind":"mongodb"' ||
    { echo "ehr.sh: artio-extract finds no MongoDB connector; run ./setup.sh to install the connector into ~/.artio/connectors" >&2; exit 2; } ;;
esac
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*"; }

log "EHR set: $* ($(( $# * 18 )) pipelines)"
"$PY" ehr/ehr.py register "$@"
# Two pipelines in every kind protect a column with an Artio Custody token.
./estate.sh up custody >/dev/null && log "Artio Custody up"

status=0
batch() {  # <engine or -> <kind>...: start the engine, load its kinds, run them, stop it
  engine=$1; shift
  [ $# -gt 0 ] || return 0
  if [ "$engine" != - ]; then
    if ./estate.sh up "$engine" >/dev/null; then log "$engine up"
    else log "$*: $engine did not start (above); its pipelines were not run"; status=1; ./estate.sh down "$engine"; return 0; fi
  fi
  # A source that did not load is reported as that, not as 18 failed runs.
  if ! "$PY" ehr/ehr.py data "$@"; then
    log "$*: the source did not load (above); its pipelines were not run"; status=1
  else
    "$PY" ehr/ehr.py run "$@" || status=1
    # The EBCDIC files read a second way: mainframeconv, from the copybook
    # alone, must give back every row they were written from.
    case " $* " in *" ebcdic "*) "$PY" ehr/ehr.py mainframeconv ebcdic || status=1 ;; esac
  fi
  # The branch Postgres is the banking day's too; the others are only ours.
  [ "$engine" = - ] || [ "$engine" = src-pg ] || ./estate.sh down "$engine"
}
pick() { for k in "$@"; do case " $SELECTED " in *" $k "*) printf '%s ' "$k" ;; esac; done; }
SELECTED=" $* "
# shellcheck disable=SC2046 # pick prints names from the fixed list on this line, one word each; the split makes each its own argument
batch - $(pick csv jsonl parquet avro fixed ebcdic sqlite)
# shellcheck disable=SC2046 # pick prints 'postgres' or nothing; the split drops the argument when it is not selected
batch src-pg $(pick postgres)
for pair in mysql:mysql mariadb:mariadb oracle:oracle mssql:sqlserver db2:db2 sybase:sybase hana:hana mongodb:mongodb; do
  # shellcheck disable=SC2046 # pick prints the one fixed name from the pair list, or nothing; the split drops it when not selected
  batch "${pair%%:*}" $(pick "${pair#*:}")
done
log "EHR set done$( [ $status = 0 ] || echo ': some pipelines failed (above)')"
exit $status
