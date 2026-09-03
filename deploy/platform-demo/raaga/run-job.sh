#!/bin/sh
# What a Raaga job runs on this machine. The first argument names the kind
# of job; the environment, binaries and evidence paths are the demo's, so the
# job's command in Raaga is short and holds no secret.
#
#   run-job.sh estate <phase>                    bring the estate to a phase (starts what it needs, stops the rest)
#   run-job.sh ingest <contract name> [args]     snook-run, with Raaga evidence
#   run-job.sh etl <pipeline name> [--param k=v] snook-etl; a value of @first-append names the
#                                                first append snapshot of raw.customer_profile
#   run-job.sh oracle-day2                       apply the day-2 changes to the Oracle profile
set -eu
D=$(cd "$(dirname "$0")/.." && pwd)
kind=$1; shift
case "$kind" in
  estate)
    exec "$D/estate.sh" "$1" ;;
  oracle-day2)
    exec "$D/oracle/day2.sh" ;;
esac
. "$D/env.sh"
export PATH="${SNOOK_BIN:-$HOME/.snook/bin}:$PATH"
name=$1; shift
case "$kind" in
  ingest)
    out="$D/evidence/runs/$name"; mkdir -p "$out"
    exec snook-run run "$D/contracts/$name.yaml" -state "$D/.state/runs" -bin-dir "${SNOOK_BIN:-$HOME/.snook/bin}" \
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
    # shellcheck disable=SC2086
    cd "$D/etl" && exec snook-etl run --file "$name.pipeline.json" --connections-file connections.json --catalogs-file catalogs.json \
      --warehouse "$D/.state/etl-warehouse" --manifest-dir "$out" $args ;;
  *) echo "run-job.sh: unknown kind $kind" >&2; exit 2 ;;
esac
