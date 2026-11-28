#!/usr/bin/env bash
#
# Replay the OpenLineage events from a artio-run governance bundle into Marquez.
#
#   ./deploy/marquez/replay.sh path/to/governance-bundle.json
#
# The bundle already contains well-formed OpenLineage RunEvents — artio-run emits
# them as part of every run — so this posts them verbatim rather than
# transforming anything. If Marquez renders something different from what the
# bundle says, the bug is in the bundle, which is the point of replaying rather
# than pushing live.
#
# Marquez accepts one event per POST to /api/v1/lineage and returns 201.

set -euo pipefail

BUNDLE="${1:-}"
MARQUEZ_URL="${MARQUEZ_URL:-http://localhost:${MARQUEZ_API_PORT:-5051}}"

if [[ -z "$BUNDLE" ]]; then
  echo "usage: $0 <governance-bundle.json>" >&2
  exit 2
fi
if [[ ! -f "$BUNDLE" ]]; then
  echo "no such bundle: $BUNDLE" >&2
  exit 2
fi
for tool in jq curl; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 2; }
done

count=$(jq '.openlineage_events | length' "$BUNDLE")
if [[ "$count" == "0" || "$count" == "null" ]]; then
  echo "bundle carries no openlineage_events" >&2
  exit 1
fi

echo "posting $count event(s) to $MARQUEZ_URL"

failed=0
for i in $(seq 0 $((count - 1))); do
  event=$(jq -c ".openlineage_events[$i]" "$BUNDLE")
  type=$(jq -r ".openlineage_events[$i].eventType" "$BUNDLE")

  status=$(curl -sS -o /tmp/marquez-replay-body -w '%{http_code}' \
    -X POST "$MARQUEZ_URL/api/v1/lineage" \
    -H 'Content-Type: application/json' \
    --data "$event") || status=000

  if [[ "$status" == "200" || "$status" == "201" ]]; then
    echo "  $type -> $status"
  else
    echo "  $type -> $status" >&2
    sed -n '1,5p' /tmp/marquez-replay-body >&2 || true
    failed=1
  fi
done
rm -f /tmp/marquez-replay-body

if [[ "$failed" != "0" ]]; then
  echo "one or more events were rejected" >&2
  exit 1
fi

# Report what a reader should expect to see, so a silently-dropped facet is
# obvious. Marquez drops column lineage whose inputFields carry no
# `transformations` array, and does so without complaint — the run looks fine and
# the UI is simply empty.
masked=$(jq -r '
  [ .openlineage_events[].outputs[]?
    | select(.facets.columnLineage != null)
    | .facets.columnLineage.fields
    | to_entries[]
    | select(any(.value.inputFields[].transformations[]; .masking == true))
    | .key ] | unique | join(", ")' "$BUNDLE")

echo
if [[ -n "$masked" ]]; then
  echo "masked columns in this bundle: $masked"
  echo "these should appear in Marquez with a masking transformation on the edge."
else
  echo "no masked columns in this bundle."
fi
echo "open http://localhost:${MARQUEZ_WEB_PORT:-3000}"
