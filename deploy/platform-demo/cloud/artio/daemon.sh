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
# Reads the clouds' secrets from Vault. No secret is printed, and none reaches
# a process's argument list — `--from-literal` did, which `ps` shows to every
# user on the machine; see `secret` below. The image must
# already be in the primary's registry (cloud/artio/deploy-<cluster>.sh
# builds and pushes it).
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
STOP=0; [ "${1:-}" = stop ] && { STOP=1; shift; }
PRIMARY="${1:?usage: daemon.sh [stop] <aws|gcp|azure>}"
case "$PRIMARY" in aws|gcp|azure) ;; *) echo "daemon.sh: unknown primary $PRIMARY" >&2; exit 2 ;; esac

# Every cloud's secret, because a daemon on one cloud writes into another and
# needs that other's credentials. The primary's own side needs none: the pod
# reaches its own catalog and store with its own identity. Each is named to
# the function, not as an argument to `.`, which a POSIX sh does not pass;
# a secret that does not load stops the script (set -e).
# shellcheck source=SCRIPTDIR/../../vault/env.sh
. "$D/vault/env.sh"
artio_vault_env cloud/azure
artio_vault_env cloud/databricks
artio_vault_env cloud/gcp
artio_vault_env cloud/aws

case "$PRIMARY" in
  aws)   aws eks update-kubeconfig --region "${AWS_REGION:?}" --name "${CLUSTER:-artio-demo}" --kubeconfig "$D/.state/vault/eks.kubeconfig" >/dev/null
         KUBE="$D/.state/vault/eks.kubeconfig"; SC=gp3
         ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
         IMAGE="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com/artio-drd:demo" ;;
  gcp)   KUBE=$(sh "$D/cloud/gcp/kubeconfig.sh" | tail -1); SC=standard-rwo
         IMAGE="${GCP_REGION:-us-central1}-docker.pkg.dev/$GCP_PROJECT/artio-demo/artio-drd:demo" ;;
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

# secret NAME KEY=VALUE... — create a Secret without any value reaching argv.
#
# `kubectl create secret --from-literal=K=V` puts V in kubectl's own argument
# list, where `ps` shows it to every user on the machine for as long as the
# call runs, and where a shell may also record it in history. Reading the
# value from Vault first does not help: the exposure is the exec, not the
# source. The manifest goes in on stdin instead.
#
# Values are base64-encoded into `data:` rather than written as `stringData:`
# so nothing has to survive YAML quoting — a secret containing a colon, a
# newline or a leading `{` is otherwise a corrupted secret rather than an
# error. printf is a shell builtin, so encoding forks nothing that carries the
# value in its arguments either.
secret() {
  name=$1
  shift
  {
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\ntype: Opaque\ndata:\n' "$name"
    for pair in "$@"; do
      printf '  %s: %s\n' "${pair%%=*}" "$(printf '%s' "${pair#*=}" | base64 | tr -d '\n')"
    done
  } | kubectl -n artio-orchestra apply -f - >/dev/null
}

# secret_file NAME KEY PATH — the same, for a credential that is a file.
secret_file() {
  {
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: %s\ntype: Opaque\ndata:\n' "$1"
    printf '  %s: %s\n' "$2" "$(base64 < "$3" | tr -d '\n')"
  } | kubectl -n artio-orchestra apply -f - >/dev/null
}

# The clouds this primary actually replicates to, plus itself. A cluster is
# given the credentials for those and no others: provisioning all three
# everywhere meant one compromised cluster yielded every cloud's keys, which
# is a blast radius no convenience is worth.
peers_of() {
  awk '/^clouds:/{inside=1; next} /^[a-z]/{inside=0} inside && /^  [a-z]+:/{gsub(/[ :]/,""); print}' \
    "$D/cloud/artio/estate.yaml"
}
needs() {
  peers_of | grep -qx "$1"
}

if [ "$STOP" = 1 ]; then
  kubectl -n artio-orchestra delete deploy -l component=artio-iceberg >/dev/null 2>&1 || true
  kubectl -n artio-orchestra delete job artio-dr-once >/dev/null 2>&1 || true
  echo "$PRIMARY: replication stopped; its replicas stay where they are"
  exit 0
fi

# The peers' credentials, for the clouds this estate actually names. Each is
# written through `secret`, which keeps the values out of every process's
# arguments; see its comment.
kubectl -n artio-orchestra delete secret artio-peer-aws artio-peer-gcp artio-peer-gcp-key artio-unity >/dev/null 2>&1 || true

if needs aws; then
  secret artio-peer-aws \
    "AWS_ACCESS_KEY_ID=${AWS_ACCESS_KEY_ID:?}" "AWS_SECRET_ACCESS_KEY=${AWS_SECRET_ACCESS_KEY:?}"
fi

if needs gcp; then
  secret artio-peer-gcp "GCP_PROJECT=${GCP_PROJECT:?}" \
    "GCP_BIGLAKE_CATALOG=${GCP_BIGLAKE_CATALOG:?}" "ARTIO_GCS_BUCKET=${ARTIO_GCS_BUCKET:?}"
  # The Google credential is a file, and the estate names the same GCP entry
  # from both ends, so every cluster that replicates to or from GCP needs it.
  secret_file artio-peer-gcp-key key.json "${GOOGLE_APPLICATION_CREDENTIALS:?}"
fi

if needs azure; then
  secret artio-unity "CATALOG_URI=${CATALOG_URI:?}" \
    "DATABRICKS_CATALOG=${DATABRICKS_CATALOG:?}" "OAUTH_URI=${OAUTH_URI:?}" \
    "CATALOG_SCOPE=${CATALOG_SCOPE:?}"
  # artio-azure holds the service principal the Unity catalog authenticates;
  # the AKS cluster already has it, the others are given it here.
  kubectl -n artio-orchestra get secret artio-azure >/dev/null 2>&1 || secret artio-azure \
    "AZURE_CLIENT_ID=${AZURE_CLIENT_ID:?}" "AZURE_CLIENT_SECRET=${AZURE_CLIENT_SECRET:?}" \
    "AZURE_TENANT_ID=${AZURE_TENANT_ID:?}"
fi

kubectl -n artio-orchestra delete configmap artio-target >/dev/null 2>&1 || true
kubectl -n artio-orchestra create configmap artio-target --from-literal=AWS_REGION="${AWS_REGION:?}" \
  --from-literal=ARTIO_CLOUD_BUCKET="${ARTIO_CLOUD_BUCKET:?}" --from-literal=ARTIO_GCS_BUCKET="$ARTIO_GCS_BUCKET" \
  --from-literal=GCP_PROJECT="$GCP_PROJECT" --from-literal=GCP_BIGLAKE_CATALOG="$GCP_BIGLAKE_CATALOG" \
  --from-literal=ARTIO_ADLS_ACCOUNT="${ARTIO_ADLS_ACCOUNT:-}" --from-literal=ARTIO_ADLS_CONTAINER="${ARTIO_ADLS_CONTAINER:-lake}" >/dev/null

kubectl -n artio-orchestra delete configmap artio-dr-config >/dev/null 2>&1 || true
kubectl -n artio-orchestra create configmap artio-dr-config --from-file=estate.yaml="$D/cloud/artio/estate.yaml" >/dev/null
if [ "${ONCE:-0}" = 1 ]; then
  kubectl -n artio-orchestra delete job artio-dr-once >/dev/null 2>&1 || true
  sed -e "s|REPLACE_IMAGE|$IMAGE|" -e "s|REPLACE_SC|$SC|" -e "s|REPLACE_SELF|$PRIMARY|" \
    "$D/cloud/artio/job.yaml" | kubectl apply -f - >/dev/null
  for _ in $(seq 1 60); do kubectl -n artio-orchestra get pods -l app=artio-dr-once -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running\|Succeeded\|Failed" && break; sleep 5; done
  kubectl -n artio-orchestra logs -f job/artio-dr-once 2>&1 | cut -c1-200
  kubectl -n artio-orchestra get job artio-dr-once -o jsonpath='job: succeeded={.status.succeeded} failed={.status.failed}'; echo
  exit 0
fi
sed -e "s|REPLACE_IMAGE|$IMAGE|" -e "s|REPLACE_SC|$SC|" -e "s|REPLACE_SELF|$PRIMARY|" \
  "$D/cloud/artio/daemon.yaml" | kubectl apply -f - >/dev/null
kubectl -n artio-orchestra rollout restart deploy/artio-dr >/dev/null 2>&1 || true
kubectl -n artio-orchestra rollout status deploy/artio-dr --timeout=420s
echo "daemon artio-dr: self=$PRIMARY, replicating to the rest of the estate, polling every 30s"
kubectl -n artio-orchestra get deploy -l component=artio-iceberg
