#!/bin/sh
# What a Artio Orchestra job runs on this machine. The first argument names the kind
# of job; the environment, binaries and evidence paths are the demo's, so the
# job's command in Artio Orchestra is short and holds no secret.
#
#   run-job.sh estate <phase>                    bring the estate to a phase (starts what it needs, stops the rest)
#   run-job.sh ingest <contract name> [args]     artio-run, with Artio Orchestra evidence; a table source continues
#                                                from its last run (the first run is the full load) unless
#                                                the run parameter mode=full asks for a reload
#   run-job.sh reverse <contract name> [args]    a reverse pipeline (reverse/<name>.yaml): artio-run reads the lake,
#                                                the vaults reveal under the job's grant, the values go on site;
#                                                the job's identity token is Artio Orchestra's (ARTIO_REVEAL_TOKEN_FILE)
#   run-job.sh etl <pipeline name> [--param k=v] artio-etl; a value of @first-append names the
#                                                first append snapshot of raw.customer_profile
#   run-job.sh oracle-day2                       apply a day's changes to the KYC profile, in the
#                                                bank's core database (Oracle, or Postgres: env.sh)
#   run-job.sh oracle-schema                     the KYC table's schema change, in the same database
#   run-job.sh archive <contract name>           move files a contract ingested before it named an archive (one-off)
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
kind=$1; shift
# The bank's core database, where the KYC profile lives (the job names keep
# "oracle", which is what they meant before the profile could live elsewhere).
CORE_DB=${ARTIO_CORE_DB:-$(cat "$D/.state/core-db" 2>/dev/null || echo oracle)}
case "$kind" in
  estate)
    exec "$D/estate.sh" "$1" ;;
  oracle-day2)
    exec "$D/$CORE_DB/day2.sh" ;;
  oracle-schema)
    exec "$D/$CORE_DB/day4-schema.sh" ;;
esac
. "$D/env.sh"
export PATH="${ARTIO_BIN:-$HOME/.artio/bin}:$PATH"
# Where a run's contracts, run state and evidence live: the demo's own, unless
# the job names others (the scale runs keep theirs under scale-gcp/).
CONTRACTS=${ARTIO_CONTRACTS_DIR:-$D/contracts}
# A contract that reads the core database has a twin per database
# (<name>.postgres.yaml beside <name>.yaml): the one for this run's.
contract_file() { if [ -f "$CONTRACTS/$1.$ARTIO_CORE_DB.yaml" ]; then echo "$CONTRACTS/$1.$ARTIO_CORE_DB.yaml"; else echo "$CONTRACTS/$1.yaml"; fi; }
# The contracts and pipelines name their lake, bank-lake; which lake that is
# here is the catalogs file env.sh chose for ARTIO_TARGET (ARTIO_CATALOGS_FILE),
# read by artio-run and artio-etl alike. The contracts name the demo's files
# relative to this directory, so the runs start here.
cd "$D"
RUNSTATE=${ARTIO_RUN_STATE:-$D/.state/runs}
EVIDENCE=${ARTIO_EVIDENCE_DIR:-$D/evidence}
# Each ingestion's Artio Orchestra context (dataset, definition version,
# classification): the demo's own beside this script, unless the job names
# a directory of its own (the EHR set writes one per contract; a job the
# Onboard schema page registers names its contract revision's directories).
CONTEXTS=${ARTIO_CONTEXT_DIR:-$D/artio-orchestra}
name=$1; shift
case "$kind" in
  archive)
    exec artio-run archive "$(contract_file "$name")" -state "$RUNSTATE" -to "$D/.state/archive" ;;
  ingest)
    out="$EVIDENCE/runs/$name"; mkdir -p "$out"
    # What Artio Orchestra released this run for, if a file watch did: on the record.
    [ -n "${ARTIO_ORCHESTRA_WATCH_FILES:-}" ] && echo "artio-orchestra file watch: ${ARTIO_ORCHESTRA_WATCH_FILES} (${ARTIO_ORCHESTRA_WATCH_PATTERN:-} in ${ARTIO_ORCHESTRA_WATCH_PATH:-})"
    # A control file released this run: artio-run reads it from ARTIO_ORCHESTRA_MARKER_FILE.
    [ -n "${ARTIO_ORCHESTRA_MARKER_FILE:-}" ] && echo "artio-orchestra control file: ${ARTIO_ORCHESTRA_MARKER_FILE}" && echo "artio-orchestra control file parameters: $(env | grep '^ARTIO_ORCHESTRA_PARAM_' | sort | tr '\n' ' ')"
    # Every ingestion is a full snapshot of its source for the business day
    # the control file names; the contract's load.mode snapshot replaces
    # that day's partition and no other. The business date reaches artio-run
    # as -business-date (default $ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE) and, when a
    # control file released the run, from the file itself.
    echo "artio-orchestra business date: ${ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE:-(none: today)}"
    exec artio-run run "$(contract_file "$name")" -state "$RUNSTATE" -bin-dir "${ARTIO_BIN:-$HOME/.artio/bin}" \
      -artio-orchestra-context "$CONTEXTS/context-$name.json" -evidence-out "$out/artio-orchestra-evidence.json" \
      -metrics-push "$ARTIO_PUSHGATEWAY" "$@" ;;
  reverse)
    # The gateway, not the batch door: the reveal routes check a grant.
    export ARTIO_VAULT_URI="$ARTIO_REVEAL_CUSTODY_URI"
    unset ARTIO_VAULT_PATH ARTIO_VAULT_AUTH ARTIO_KEYRING_AUTH ARTIO_KEYRING_AUTH_FILE
    # The day to deliver: the run's parameter when Artio Orchestra passed one,
    # else the latest day the lake was loaded for (a scheduled run delivers
    # the newest day).
    bd=${ARTIO_ORCHESTRA_PARAM_BUSINESS_DATE:-$(cat "$RUNSTATE"/*/latest/run.json 2>/dev/null | sed -n 's/^ *"business_date": "\([0-9-]*\)".*/\1/p' | sort | tail -1)}
    echo "business date: ${bd:-(none)}"
    exec artio-run run "$D/reverse/$name.yaml" -state "$RUNSTATE" -bin-dir "${ARTIO_BIN:-$HOME/.artio/bin}" \
      ${bd:+-business-date "$bd"} "$@" ;;
  etl)
    out="$D/evidence/etl/$name"; mkdir -p "$out"
    # A snapshot named by role rather than by id, because the id does not
    # exist until the load that writes it has run, and the job is registered
    # before then. Each argument is appended to the positional list,
    # rewritten or as it came, and the originals are shifted off below:
    # the list is the one array POSIX sh has, so every value stays whole.
    n=$#
    for a in "$@"; do
      case "$a" in
        snapshot=@first-append)
          id=$(curl -sf "http://localhost:$ARTIO_CATALOG_PORT/v1/namespaces/raw/tables/customer_profile" | python3 -c '
import sys, json
m = json.load(sys.stdin)["metadata"]
for s in sorted(m["snapshots"], key=lambda x: x["timestamp-ms"]):
    if s.get("summary", {}).get("operation") == "append":
        print(s["snapshot-id"]); break')
          [ -n "$id" ] || { echo "run-job.sh: raw.customer_profile has no append snapshot yet" >&2; exit 3; }
          a="snapshot=$id" ;;
      esac
      set -- "$@" "$a"
    done
    shift "$n"
    # Every run parameter Artio Orchestra handed over (a control file's fields, or the
    # console's name=value) reaches the pipeline as ${name}: a marker that
    # says effective_date=2026-09-06 is what ${effective_date} means.
    # Read the environment a line at a time and keep each value whole: a
    # control file's note has spaces in it, and word-splitting made it four
    # parameters. POSIX sh has no arrays; the positional parameters are the
    # list that survives.
    env | grep '^ARTIO_ORCHESTRA_PARAM_' | sort > "$out/.params"
    while IFS= read -r kv; do
      pname=$(printf '%s' "${kv%%=*}" | sed 's/^ARTIO_ORCHESTRA_PARAM_//' | tr '[:upper:]' '[:lower:]')
      set -- "$@" --param "$pname=${kv#*=}"
    done < "$out/.params"
    rm -f "$out/.params"
    [ -n "${ARTIO_ORCHESTRA_MARKER_FILE:-}" ] && echo "artio-orchestra control file: ${ARTIO_ORCHESTRA_MARKER_FILE}"
    echo "artio-etl parameters: $*"
    cd "$D/etl" && exec artio-etl run --file "$name.pipeline.json" --connections-file connections.json --catalogs-file "$ARTIO_CATALOGS_FILE" \
      --warehouse "$D/.state/etl-warehouse" --manifest-dir "$out" "$@" ;;
  *) echo "run-job.sh: unknown kind $kind" >&2; exit 2 ;;
esac
