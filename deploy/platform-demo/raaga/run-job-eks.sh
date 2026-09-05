#!/bin/sh
# What a Raaga agent on a cluster runs for an ETL job: the same snook-etl,
# the same pipeline definition, the same inherited business day. Where this
# differs from run-job.sh is only where things live in the pod and how the
# lake is reached — by the pod's own role, so the catalogs file names a
# region and no key — and that no source outside the lake is reachable, so
# the connections file is empty.
#
#   run-job-eks.sh etl <pipeline>          (RAAGA_PARAM_BUSINESS_DATE from the dispatch)
set -eu
kind=$1; shift; name=$1; shift
D=${PLATFORM_DEMO:-/opt/platform-demo}
export PATH="${SNOOK_BIN:-/opt/snook/bin}:$PATH"
[ "$kind" = etl ] || { echo "run-job-eks.sh runs etl jobs only; got $kind" >&2; exit 2; }
# Every RAAGA_PARAM_* becomes --param, one argument each, whatever it holds:
# the inherited parameters include the control file's note, a sentence.
set --
while IFS= read -r kv; do
  [ -n "$kv" ] || continue
  k=$(printf '%s' "${kv%%=*}" | sed 's/^RAAGA_PARAM_//' | tr 'A-Z' 'a-z'); v=${kv#*=}
  set -- "$@" --param "$k=$v"
done <<EOF
$(env | grep '^RAAGA_PARAM_' | sort)
EOF
# Which cloud this pod is in decides which files it runs: the pipelines
# re-pointed at that cloud's catalog (etl/<cloud>/, when the directory
# exists; etl/ itself for the first cloud), that cloud's catalogs file and
# its connections file. The image is the same; SNOOK_CLOUD is set at build.
CLOUD="${SNOOK_CLOUD:-eks}"
PIPES="$D/etl"; [ -d "$D/etl/$CLOUD" ] && PIPES="$D/etl/$CLOUD"
echo "snook-etl on $(hostname) in environment ${RAAGA_ENVIRONMENT:-$CLOUD} (cloud $CLOUD): $name $*"
# Nothing is written beside the code: the image is read-only, and the run's
# evidence is its log, which the agent ships to the master.
# The pod has a memory limit (agent-values.yaml); the run is told what it may
# use, well under that limit, and spills its joins to the pod's scratch space
# rather than be killed. The Go runtime is told the same ceiling, so its
# collector works harder as the limit nears instead of letting the heap
# grow to twice the live data first. The laptop's runner leaves both unbounded.
export GOMEMLIMIT="${GOMEMLIMIT:-4500MiB}"
exec snook-etl run --file "$PIPES/$name.pipeline.json" --connections-file "$D/etl/connections.$CLOUD.json" \
  --catalogs-file "$D/etl/catalogs.$CLOUD.json" --warehouse /tmp/etl-warehouse \
  -memory "${SNOOK_ETL_MEMORY:-2GiB}" -spill-dir /tmp/etl-spill "$@"
