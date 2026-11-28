#!/bin/sh
# The two tunnels to the cluster, (re)opened: the bus for this machine's
# agent, the master's API for the console, register.py and the drivers.
# Called by up-cloud.sh at start and by estate.sh whenever the API stops
# answering while the master lives in the cloud.
set -eu
cd "$(dirname "$0")"; DEMO=$(cd .. && pwd); ST="$DEMO/.state/artio-orchestra"; mkdir -p "$ST/logs"
for p in bus api; do [ -f "$ST/forward-$p.pid" ] && { kill "$(cat "$ST/forward-$p.pid")" 2>/dev/null || true; }; rm -f "$ST/forward-$p.pid"; done
nohup kubectl -n artio-orchestra port-forward svc/artio-orchestra-bus 5439:5432 > "$ST/logs/forward-bus.log" 2>&1 & echo $! > "$ST/forward-bus.pid"
nohup kubectl -n artio-orchestra port-forward svc/artio-orchestra-master-api "${ARTIO_ORCHESTRA_PORT:-8080}":8080 > "$ST/logs/forward-api.log" 2>&1 & echo $! > "$ST/forward-api.pid"
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:${ARTIO_ORCHESTRA_PORT:-8080}/health/ready >/dev/null 2>&1 && break; sleep 1; done
