#!/bin/sh
# One pipeline against the benchmark lake, timed. Prints wall, CPU and the
# ratio: a ratio near 1 is a stage running on one core.
set -eu
H=$(cd "$(dirname "$0")/.." && pwd)
name=$1; shift
export PATH="$HOME/.local/bin:$PATH"
/usr/bin/time -p snook-etl run --file "$H/bench/etl/$name.pipeline.json" \
  --connections-file "$H/../etl/connections.gke.json" --catalogs-file "$H/local/catalogs.local.json" \
  --warehouse "$H/.state/bench-warehouse" --manifest-dir "$H/.state/bench-etl/$name" \
  --param business_date=2026-09-01 "$@"
