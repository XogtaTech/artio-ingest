#!/bin/sh
cd "$(dirname "$0")/../.state/raaga" 2>/dev/null || exit 0
for p in master-api scheduler outcome-consumer agent; do [ -f $p.pid ] && kill "$(cat $p.pid)" 2>/dev/null; rm -f $p.pid; done
echo "raaga stopped"
