#!/bin/sh
# The reverse replication (GCP → AWS) as a Job on the EKS cluster: the
# image into ECR, the Google key as a Secret, the config as a ConfigMap,
# the Job, its log. Reads both clouds' secrets from Vault; prints no secret.
#
#   cloud/artio/deploy-eks.sh          (PUSH=0 to leave the image alone)
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO="$D/../../../artio-dr"
# SOURCE=azure replicates from Polaris over ADLS instead (day 11); the
# Azure secret is read as well and the target cloud's last.
SOURCE="${SOURCE:-gcp}"
[ "$SOURCE" = azure ] && . "$D/vault/env.sh" cloud/azure
. "$D/vault/env.sh" cloud/gcp
. "$D/vault/env.sh" cloud/aws
: "${AWS_REGION:?}" "${SNOOK_CLOUD_BUCKET:?}" "${SNOOK_GCS_BUCKET:?}" "${GCP_PROJECT:?}" "${GCP_BIGLAKE_CATALOG:?}" "${GOOGLE_APPLICATION_CREDENTIALS:?}"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text); REG="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
aws eks update-kubeconfig --region "$AWS_REGION" --name "${CLUSTER:-snook-demo}" >/dev/null
# The image's repository: artio-drd when the account has one (the demo user
# may push to its repositories, not make them); else the snook-etl
# repository under the tag artio-drd, which the user can push to.
IMAGE="$REG/artio-drd:demo"
aws ecr describe-repositories --repository-names artio-drd >/dev/null 2>&1 || aws ecr create-repository --repository-name artio-drd >/dev/null 2>&1 || IMAGE="$REG/snook-etl:artio-drd"
if [ "${PUSH:-1}" = 1 ]; then
  aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REG" >/dev/null
  # The binary is cross-compiled here and copied into the image: the Go
  # compiler under CPU emulation in buildx was seen to crash.
  ( cd "$ARTIO/artio-drd" && mkdir -p build && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o build/artio-drd-linux-amd64 ./cmd/artio-drd )
  docker buildx build --platform linux/amd64 --load -q -f "$ARTIO/artio-drd/Dockerfile" -t artio-drd:demo "$ARTIO/artio-drd" >/dev/null
  docker tag artio-drd:demo "$IMAGE"; docker push -q "$IMAGE" >/dev/null && echo "pushed $IMAGE"
fi
kubectl -n raaga delete secret artio-source-gcp >/dev/null 2>&1 || true
kubectl -n raaga create secret generic artio-source-gcp --from-file=key.json="$GOOGLE_APPLICATION_CREDENTIALS" >/dev/null
CFG_SUFFIX=""
kubectl -n raaga delete secret artio-source-azure >/dev/null 2>&1 || true
if [ "$SOURCE" = azure ]; then
  : "${SNOOK_ADLS_ACCOUNT:?}" "${POLARIS_CREDENTIAL:?}" "${AZURE_TENANT_ID:?}" "${AZURE_CLIENT_ID:?}" "${AZURE_CLIENT_SECRET:?}"
  CFG_SUFFIX="-azure"
  kubectl -n raaga create secret generic artio-source-azure --from-literal=AZURE_TENANT_ID="$AZURE_TENANT_ID" --from-literal=AZURE_CLIENT_ID="$AZURE_CLIENT_ID" \
    --from-literal=AZURE_CLIENT_SECRET="$AZURE_CLIENT_SECRET" --from-literal=POLARIS_CLIENT_ID="${POLARIS_CREDENTIAL%%:*}" --from-literal=POLARIS_CLIENT_SECRET="${POLARIS_CREDENTIAL#*:}" \
    --from-literal=SNOOK_ADLS_ACCOUNT="$SNOOK_ADLS_ACCOUNT" --from-literal=SNOOK_ADLS_CONTAINER="${SNOOK_ADLS_CONTAINER:-lake}" \
    --from-literal=POLARIS_PUBLIC_HOST="${POLARIS_PUBLIC_HOST:-snook-demo-polaris.eastus.cloudapp.azure.com}" >/dev/null
fi
kubectl -n raaga delete configmap artio-target artio-iceberg-config >/dev/null 2>&1 || true
kubectl -n raaga create configmap artio-target --from-literal=AWS_REGION="$AWS_REGION" --from-literal=SNOOK_CLOUD_BUCKET="$SNOOK_CLOUD_BUCKET" --from-literal=SNOOK_GCS_BUCKET="$SNOOK_GCS_BUCKET" --from-literal=GCP_PROJECT="$GCP_PROJECT" --from-literal=GCP_BIGLAKE_CATALOG="$GCP_BIGLAKE_CATALOG" >/dev/null
kubectl -n raaga create configmap artio-iceberg-config --from-file=iceberg.yaml="$D/cloud/artio/eks/iceberg${CFG_SUFFIX}.yaml" >/dev/null
kubectl -n raaga delete job artio-iceberg >/dev/null 2>&1 || true
sed "s|REPLACE_IMAGE|$IMAGE|" "$D/cloud/artio/eks/job.yaml" | kubectl apply -f - >/dev/null
echo "job artio-iceberg started $(date -u +%H:%M:%SZ)"
for _ in $(seq 1 60); do kubectl -n raaga get pods -l app=artio-iceberg -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running\|Succeeded\|Failed" && break; sleep 5; done
kubectl -n raaga logs -f job/artio-iceberg 2>&1 | cut -c1-200
kubectl -n raaga get job artio-iceberg -o jsonpath='job: succeeded={.status.succeeded} failed={.status.failed} start={.status.startTime} end={.status.completionTime}'; echo
