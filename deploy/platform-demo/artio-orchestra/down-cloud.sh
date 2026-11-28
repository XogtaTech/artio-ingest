#!/bin/sh
# Stop this machine's agent and the two forwards; the cluster keeps running.
D=$(cd "$(dirname "$0")/.." && pwd); ST="$D/.state/artio-orchestra"
for p in agent forward-bus forward-api; do [ -f "$ST/$p.pid" ] && kill "$(cat "$ST/$p.pid")" 2>/dev/null && echo "  stopped $p"; rm -f "$ST/$p.pid"; done
exit 0
