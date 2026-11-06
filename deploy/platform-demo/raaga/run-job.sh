#!/bin/sh
# What a Raaga job runs on this machine. The first argument names the kind
# of job; the environment, binaries and evidence paths are the demo's, so the
# job's command in Raaga is short and holds no secret.
#
#   run-job.sh estate <phase>                    bring the estate to a phase (starts what it needs, stops the rest)
#   run-job.sh ingest <contract name> [args]     snook-run, with Raaga evidence; a table source continues
#                                                from its last run (the first run is the full load) unless
#                                                the run parameter mode=full asks for a reload
#   run-job.sh etl <pipeline name> [--param k=v] snook-etl; a value of @first-append names the
#                                                first append snapshot of raw.customer_profile
#   run-job.sh oracle-day2                       apply the day-2 changes to the Oracle profile
#   run-job.sh archive <contract name>           move files a contract ingested before it named an archive (one-off)
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
kind=$1; shift
case "$kind" in
  estate)
    exec "$D/estate.sh" "$1" ;;
  oracle-day2)
    exec "$D/oracle/day2.sh" ;;
  oracle-schema)
    exec "$D/oracle/day4-schema.sh" ;;
esac
. "$D/env.sh"
export PATH="${SNOOK_BIN:-$HOME/.snook/bin}:$PATH"
# Where a run's contracts, run state and evidence live: the demo's own, unless
# the job names others (the scale runs keep theirs under scale-gcp/).
CONTRACTS=${SNOOK_CONTRACTS_DIR:-$D/contracts}
RUNSTATE=${SNOOK_RUN_STATE:-$D/.state/runs}
EVIDENCE=${SNOOK_EVIDENCE_DIR:-$D/evidence}
name=$1; shift
case "$kind" in
  archive)
    exec snook-run archive "$CONTRACTS/$name.yaml" -state "$RUNSTATE" -to "$D/.state/archive" ;;
  ingest)
    out="$EVIDENCE/runs/$name"; mkdir -p "$out"
    # What Raaga released this run for, if a file watch did: on the record.
    [ -n "${RAAGA_WATCH_FILES:-}" ] && echo "raaga file watch: ${RAAGA_WATCH_FILES} (${RAAGA_WATCH_PATTERN:-} in ${RAAGA_WATCH_PATH:-})"
    # A control file released this run: snook-run reads it from RAAGA_MARKER_FILE.
    [ -n "${RAAGA_MARKER_FILE:-}" ] && echo "raaga control file: ${RAAGA_MARKER_FILE}" && echo "raaga control file parameters: $(env | grep '^RAAGA_PARAM_' | sort | tr '\n' ' ')"
    # Every ingestion is a full snapshot of its source for the business day
    # the control file names; the contract's load.mode snapshot replaces
    # that day's partition and no other. The business date reaches snook-run
    # as -business-date (default $RAAGA_PARAM_BUSINESS_DATE) and, when a
    # control file released the run, from the file itself.
    echo "raaga business date: ${RAAGA_PARAM_BUSINESS_DATE:-(none: today)}"
    exec snook-run run "$CONTRACTS/$name.yaml" -state "$RUNSTATE" -bin-dir "${SNOOK_BIN:-$HOME/.snook/bin}" \
      -raaga-context "$D/raaga/context-$name.json" -evidence-out "$out/raaga-evidence.json" \
      -metrics-push "$SNOOK_PUSHGATEWAY" "$@" ;;
  etl)
    out="$D/evidence/etl/$name"; mkdir -p "$out"
    # A snapshot named by role rather than by id, because the id does not
    # exist until the load that writes it has run, and the job is registered
    # before then.
    args=""
    for a in "$@"; do
      case "$a" in
        snapshot=@first-append)
          id=$(curl -sf http://localhost:8182/v1/namespaces/raw/tables/customer_profile | python3 -c '
import sys, json
m = json.load(sys.stdin)["metadata"]
for s in sorted(m["snapshots"], key=lambda x: x["timestamp-ms"]):
    if s.get("summary", {}).get("operation") == "append":
        print(s["snapshot-id"]); break')
          [ -n "$id" ] || { echo "run-job.sh: raw.customer_profile has no append snapshot yet" >&2; exit 3; }
          a="snapshot=$id" ;;
      esac
      args="$args $a"
    done
    # Every run parameter Raaga handed over (a control file's fields, or the
    # console's name=value) reaches the pipeline as ${name}: a marker that
    # says effective_date=2026-09-06 is what ${effective_date} means.
    # Read the environment a line at a time and keep each value whole: a
    # control file's note has spaces in it, and word-splitting made it four
    # parameters. POSIX sh has no arrays; the positional parameters are the
    # list that survives.
    env | grep '^RAAGA_PARAM_' | sort > "$out/.params"
    while IFS= read -r kv; do
      pname=$(printf '%s' "${kv%%=*}" | sed 's/^RAAGA_PARAM_//' | tr '[:upper:]' '[:lower:]')
      set -- "$@" --param "$pname=${kv#*=}"
    done < "$out/.params"
    rm -f "$out/.params"
    [ -n "${RAAGA_MARKER_FILE:-}" ] && echo "raaga control file: ${RAAGA_MARKER_FILE}"
    echo "snook-etl parameters:$args $*"
    # shellcheck disable=SC2086
    cd "$D/etl" && exec snook-etl run --file "$name.pipeline.json" --connections-file connections.json --catalogs-file catalogs.json \
      --warehouse "$D/.state/etl-warehouse" --manifest-dir "$out" $args "$@" ;;
  *) echo "run-job.sh: unknown kind $kind" >&2; exit 2 ;;
esac
