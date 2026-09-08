#!/bin/sh
# Artio DR's daemons for the cloud that owns the workload today.
#
# The replicator runs on the primary and pushes outward, one daemon per cloud
# it replicates to. The standbys hold replicas and run nothing. A workload
# swap is therefore two commands: stop the old primary's daemons, start the
# new primary's — and the direction of DR follows the workload, which is what
# a swap means.
#
#   cloud/artio/daemon.sh gcp              # the daemon on GKE, to aws and azure
#   cloud/artio/daemon.sh stop gcp         # the primary steps down
#
# One deployment, one image and one config file (estate.yaml) on every cloud.
# The only thing that differs is ARTIO_SELF, which tells the process which
# entry of the estate it is; the others become its targets.
#
#   PUSH=1 cloud/artio/daemon.sh azure     # build the image and push it first
#   ONCE=1 cloud/artio/daemon.sh azure     # one pass as a Job, not the daemon
#
# Reads the clouds' secrets from Vault; prints no secret. The image must
# already be in the primary's registry (cloud/artio/deploy-<cluster>.sh
# builds and pushes it).
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
STOP=0; [ "${1:-}" = stop ] && { STOP=1; shift; }
PRIMARY="${1:?usage: daemon.sh [stop] <aws|gcp|azure>}"
case "$PRIMARY" in aws|gcp|azure) ;; *) echo "daemon.sh: unknown primary $PRIMARY" >&2; exit 2 ;; esac

# Every cloud's secret, because a daemon on one cloud writes into another and
# needs that other's credentials. The primary's own side needs none: the pod
# reaches its own catalog and store with its own identity.
. "$D/vault/env.sh" cloud/azure
. "$D/vault/env.sh" cloud/databricks
. "$D/vault/env.sh" cloud/gcp
. "$D/vault/env.sh" cloud/aws

case "$PRIMARY" in
  aws)   aws eks update-kubeconfig --region "${AWS_REGION:?}" --name "${CLUSTER:-snook-demo}" --kubeconfig "$D/.state/vault/eks.kubeconfig" >/dev/null
         KUBE="$D/.state/vault/eks.kubeconfig"; SC=gp3
         ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
         IMAGE="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com/artio-drd:demo" ;;
  gcp)   KUBE=$(sh "$D/cloud/gcp/kubeconfig.sh" | tail -1); SC=standard-rwo
         IMAGE="${GCP_REGION:-us-central1}-docker.pkg.dev/$GCP_PROJECT/snook-demo/artio-drd:demo" ;;
  azure) KUBE="${AKS_KUBECONFIG:?}"; SC=default
         IMAGE="${ACR_LOGIN_SERVER:?}/artio-drd:demo" ;;
esac
export KUBECONFIG="$KUBE"

# The image, when asked for. It is the same binary everywhere; each cloud's
# cluster can only pull from its own registry, so it is pushed to each.
if [ "${PUSH:-0}" = 1 ]; then
  ARTIO="$D/../../../artio-dr"
  ( cd "$ARTIO/artio-drd" && mkdir -p build && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
      go build -trimpath -ldflags='-s -w' -o build/artio-drd-linux-amd64 ./cmd/artio-drd )
  docker buildx build --platform linux/amd64 --load -q -f "$ARTIO/artio-drd/Dockerfile" -t artio-drd:demo "$ARTIO/artio-drd" >/dev/null
  case "$PRIMARY" in
    aws)   aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "${IMAGE%%/*}" >/dev/null ;;
    gcp)   cat "$GOOGLE_APPLICATION_CREDENTIALS" | docker login -u _json_key --password-stdin "https://${IMAGE%%/*}" >/dev/null ;;
    azure) printf '%s' "$AZURE_CLIENT_SECRET" | docker login "$ACR_LOGIN_SERVER" -u "$AZURE_CLIENT_ID" --password-stdin >/dev/null ;;
  esac
  docker tag artio-drd:demo "$IMAGE"; docker push -q "$IMAGE" >/dev/null && echo "pushed $IMAGE"
fi

if [ "$STOP" = 1 ]; then
  kubectl -n raaga delete deploy -l component=artio-iceberg >/dev/null 2>&1 || true
  kubectl -n raaga delete job artio-dr-once >/dev/null 2>&1 || true
  echo "$PRIMARY: replication stopped; its replicas stay where they are"
  exit 0
fi

# The peers' credentials. Each is created whether or not this run's targets
# need it, so a later target needs no second visit; the daemon reads only the
# ones its config names.
kubectl -n raaga delete secret artio-peer-aws artio-peer-gcp artio-peer-gcp-key artio-unity >/dev/null 2>&1 || true
kubectl -n raaga create secret generic artio-peer-aws \
  --from-literal=AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:?}" --from-literal=AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:?}" >/dev/null
kubectl -n raaga create secret generic artio-peer-gcp \
  --from-literal=GCP_PROJECT="${GCP_PROJECT:?}" --from-literal=GCP_BIGLAKE_CATALOG="${GCP_BIGLAKE_CATALOG:?}" \
  --from-literal=SNOOK_GCS_BUCKET="${SNOOK_GCS_BUCKET:?}" >/dev/null
# The Google key is a file, and every cluster gets the real one: the estate
# file names it for the GCP entry whether that entry is this cloud or another,
# because the same block is read from both ends.
kubectl -n raaga create secret generic artio-peer-gcp-key --from-file=key.json="${GOOGLE_APPLICATION_CREDENTIALS:?}" >/dev/null
kubectl -n raaga create secret generic artio-unity --from-literal=CATALOG_URI="${CATALOG_URI:?}" \
  --from-literal=DATABRICKS_CATALOG="${DATABRICKS_CATALOG:?}" --from-literal=OAUTH_URI="${OAUTH_URI:?}" \
  --from-literal=CATALOG_SCOPE="${CATALOG_SCOPE:?}" >/dev/null
# snook-azure holds the service principal the Unity catalog authenticates; the
# AKS cluster already has it, the others are given it here.
kubectl -n raaga get secret snook-azure >/dev/null 2>&1 || kubectl -n raaga create secret generic snook-azure \
  --from-literal=AZURE_CLIENT_ID="${AZURE_CLIENT_ID:?}" --from-literal=AZURE_CLIENT_SECRET="${AZURE_CLIENT_SECRET:?}" \
  --from-literal=AZURE_TENANT_ID="${AZURE_TENANT_ID:?}" >/dev/null
kubectl -n raaga delete configmap artio-target >/dev/null 2>&1 || true
kubectl -n raaga create configmap artio-target --from-literal=AWS_REGION="${AWS_REGION:?}" \
  --from-literal=SNOOK_CLOUD_BUCKET="${SNOOK_CLOUD_BUCKET:?}" --from-literal=SNOOK_GCS_BUCKET="$SNOOK_GCS_BUCKET" \
  --from-literal=GCP_PROJECT="$GCP_PROJECT" --from-literal=GCP_BIGLAKE_CATALOG="$GCP_BIGLAKE_CATALOG" \
  --from-literal=SNOOK_ADLS_ACCOUNT="${SNOOK_ADLS_ACCOUNT:-}" --from-literal=SNOOK_ADLS_CONTAINER="${SNOOK_ADLS_CONTAINER:-lake}" >/dev/null

kubectl -n raaga delete configmap artio-dr-config >/dev/null 2>&1 || true
kubectl -n raaga create configmap artio-dr-config --from-file=estate.yaml="$D/cloud/artio/estate.yaml" >/dev/null
if [ "${ONCE:-0}" = 1 ]; then
  kubectl -n raaga delete job artio-dr-once >/dev/null 2>&1 || true
  sed -e "s|REPLACE_IMAGE|$IMAGE|" -e "s|REPLACE_SC|$SC|" -e "s|REPLACE_SELF|$PRIMARY|" \
    "$D/cloud/artio/job.yaml" | kubectl apply -f - >/dev/null
  for _ in $(seq 1 60); do kubectl -n raaga get pods -l app=artio-dr-once -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running\|Succeeded\|Failed" && break; sleep 5; done
  kubectl -n raaga logs -f job/artio-dr-once 2>&1 | cut -c1-200
  kubectl -n raaga get job artio-dr-once -o jsonpath='job: succeeded={.status.succeeded} failed={.status.failed}'; echo
  exit 0
fi
sed -e "s|REPLACE_IMAGE|$IMAGE|" -e "s|REPLACE_SC|$SC|" -e "s|REPLACE_SELF|$PRIMARY|" \
  "$D/cloud/artio/daemon.yaml" | kubectl apply -f - >/dev/null
kubectl -n raaga rollout restart deploy/artio-dr >/dev/null 2>&1 || true
kubectl -n raaga rollout status deploy/artio-dr --timeout=420s
echo "daemon artio-dr: self=$PRIMARY, replicating to the rest of the estate, polling every 30s"
kubectl -n raaga get deploy -l component=artio-iceberg
