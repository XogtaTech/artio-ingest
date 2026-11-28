#!/bin/sh
# Run one scale pipeline against the local lake, the catalog name
# "gcp-biglake" mapped to MinIO + the local REST catalog: the chain proven
# here, on small data, before it runs on GKE.
#
#   scale-gcp/local/run-etl.sh <pipeline> <business_date> [pipeline dir]
set -eu
H=$(cd "$(dirname "$0")/.." && pwd)
name=$1; bd=$2; dir=${3:-$H/../etl/gke}
out="$H/.state/etl-local/$name"; mkdir -p "$out"
export PATH="$HOME/.local/bin:$PATH"
exec artio-etl run --file "$dir/$name.pipeline.json" --connections-file "$H/../etl/connections.gke.json" \
  --catalogs-file "$H/local/catalogs.local.json" --warehouse "$H/.state/etl-warehouse" \
  --manifest-dir "$out" --param business_date="$bd"
