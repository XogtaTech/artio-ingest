#!/bin/sh
# Renders artio-orchestra's charts with every values file the demo's cloud
# scripts give them. A chart refuses a value its schema does not know.
#
#   cloud/charts-test.sh <artio-orchestra checkout>
#
# The Airflow subchart is off in all of them and is left out, so nothing is
# downloaded.
set -eu
D=$(cd "$(dirname "$0")/.." && pwd); O=${1:?the artio-orchestra checkout}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cp -R "$O/deploy/helm/master" "$O/deploy/helm/agent" "$T/"
for c in master agent; do
  sed '/^dependencies:/,$d' "$T/$c/Chart.yaml" > "$T/Chart.yaml"; mv "$T/Chart.yaml" "$T/$c/Chart.yaml"; rm -f "$T/$c/Chart.lock"
done
n=0 bad=0
for v in "$D"/cloud/*/master-values.yaml "$D"/cloud/*/agent-values.yaml "$D"/scale-gcp/gke/agent-values.yaml; do
  [ -f "$v" ] || continue
  c=$(basename "$v" -values.yaml); n=$((n + 1))
  if helm template demo "$T/$c" -f "$v" > /dev/null 2> "$T/err"; then echo "ok   $c ${v#"$D"/}"
  else echo "FAIL $c ${v#"$D"/}"; cat "$T/err"; bad=1; fi
done
[ "$n" -ge 5 ] || { echo "FAIL: $n values files found, not the five there are"; bad=1; }
exit $bad
