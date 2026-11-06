#!/bin/sh
# Benchmark one pipeline with a given snook-etl binary and flags.
set -eu
H=$(cd "$(dirname "$0")/.." && pwd)
bin=$1; name=$2; shift 2
/usr/bin/time -p "$bin" run --file "$H/bench/etl/$name.pipeline.json" \
  --connections-file "$H/../etl/connections.gke.json" --catalogs-file "$H/local/catalogs.local.json" \
  --warehouse "$H/.state/bench-warehouse" --manifest-dir "$H/.state/bench-etl/$name" \
  --param business_date=2026-09-01 "$@"
