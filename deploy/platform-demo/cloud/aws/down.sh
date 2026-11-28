#!/bin/sh
# Stop paying for the cluster's nodes without losing the cluster: scale the
# nodegroup to zero. The control plane ($0.10/h) stays until the cluster is
# deleted; `up` brings the nodes back and the pods with them, their state
# on the bus's volume. The demo user may not hold eks:UpdateNodegroupConfig;
# the command is then printed for CloudShell.
#
#   . vault/env.sh cloud/aws && cloud/aws/down.sh [up]
set -eu
: "${AWS_REGION:?}"
CLUSTER="${CLUSTER:-artio-demo}"; NODEGROUP="${NODEGROUP:-work5}"
case "${1:-down}" in
  up)   want="minSize=0,maxSize=2,desiredSize=2" ;;
  down) want="minSize=0,maxSize=2,desiredSize=0" ;;
  *) echo "down.sh [up|down]" >&2; exit 2 ;;
esac
cmd="aws eks update-nodegroup-config --region $AWS_REGION --cluster-name $CLUSTER --nodegroup-name $NODEGROUP --scaling-config $want"
if $cmd >/dev/null 2>&1; then
  echo "nodegroup $NODEGROUP: $want"
else
  echo "not permitted from this machine; in CloudShell:"; echo "  $cmd"
fi
