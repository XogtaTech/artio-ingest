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
# The notification routes the scripts write into a Secret, which no chart sees:
# Orchestra refuses to start with an address that is no https one.
for s in "$D"/cloud/*/deploy.sh; do
  sed -n "s/.*webhooks\.json='\({.*}\)'.*/\1/p" "$s" > "$T/routes"
  [ -s "$T/routes" ] || continue
  if PYTHONPATH="$O/libs/artio_orchestra_identity/src" python3 -c '
import json, sys
from artio_orchestra_identity.own_link import require_own_link_url
for line in open(sys.argv[1]):
    for name, url in json.loads(line).items():
        require_own_link_url(url, name)' "$T/routes" 2> "$T/err"; then echo "ok   notification routes ${s#"$D"/}"
  else echo "FAIL notification routes ${s#"$D"/}"; tail -1 "$T/err"; bad=1; fi
  r=1
done
[ "${r:-0}" = 1 ] || { echo "FAIL: no script with notification routes found"; bad=1; }
[ "$n" -ge 5 ] || { echo "FAIL: $n values files found, not the five there are"; bad=1; }
exit $bad
