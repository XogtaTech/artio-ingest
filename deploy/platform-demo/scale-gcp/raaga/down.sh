#!/bin/sh
# Stop what scale-gcp/raaga/up.sh started; the registry and the bus keep their data.
H=$(cd "$(dirname "$0")/.." && pwd); ST="$H/.state/raaga"
for p in agent outcome-consumer scheduler master-api forward-bus; do
	[ -f "$ST/$p.pid" ] && { kill "$(cat "$ST/$p.pid")" 2>/dev/null && echo "stopped $p"; }; rm -f "$ST/$p.pid"
done
pkill -f "port-forward svc/raaga-bus" 2>/dev/null || true
