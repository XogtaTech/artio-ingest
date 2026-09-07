#!/bin/sh
# The replicator on AKS: build the image for the cluster and push it to the
# registry with the service principal as the password, make the secrets and
# the config, run the Job, follow its log. Reads both clouds' secrets from
# Vault; prints no secret.
#
#   cloud/artio/deploy-aks.sh          (PUSH=0 to leave the image alone)
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO="$D/../../../artio-dr"
# Both clouds' secrets, the source's (AWS) last so the generic names — the
# bucket the tables live in — are the source's.
. "$D/vault/env.sh" cloud/azure
[ "${TARGET:-polaris}" = unity ] && . "$D/vault/env.sh" cloud/databricks
. "$D/vault/env.sh" cloud/aws
: "${AKS_KUBECONFIG:?}" "${ACR_LOGIN_SERVER:?}" "${AZURE_CLIENT_ID:?}" "${AZURE_CLIENT_SECRET:?}" "${SNOOK_ADLS_ACCOUNT:?}" "${POLARIS_CREDENTIAL:?}" \
  "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}" "${AWS_REGION:?}" "${SNOOK_CLOUD_BUCKET:?}"
# TARGET=unity replicates into Unity Catalog instead of Polaris (day 12 on).
TARGET="${TARGET:-polaris}"; DIR=aks; [ "$TARGET" = unity ] && DIR=dbx
export KUBECONFIG="$AKS_KUBECONFIG"
if [ "${PUSH:-1}" = 1 ]; then
  printf '%s' "$AZURE_CLIENT_SECRET" | docker login "$ACR_LOGIN_SERVER" -u "$AZURE_CLIENT_ID" --password-stdin >/dev/null 2>&1
  ( cd "$ARTIO/artio-drd" && mkdir -p build && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o build/artio-drd-linux-amd64 ./cmd/artio-drd )
  docker buildx build --platform linux/amd64 --load -q -f "$ARTIO/artio-drd/Dockerfile" -t artio-drd:demo "$ARTIO/artio-drd" >/dev/null
  docker tag artio-drd:demo "$ACR_LOGIN_SERVER/artio-drd:demo"; docker push -q "$ACR_LOGIN_SERVER/artio-drd:demo" >/dev/null && echo "pushed $ACR_LOGIN_SERVER/artio-drd:demo"
fi
kubectl -n raaga delete secret artio-source-aws artio-polaris artio-unity >/dev/null 2>&1 || true
kubectl -n raaga create secret generic artio-source-aws --from-literal=AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" --from-literal=AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" >/dev/null
if [ "$TARGET" = unity ]; then
  : "${CATALOG_URI:?}" "${DATABRICKS_CATALOG:?}" "${OAUTH_URI:?}" "${CATALOG_SCOPE:?}"
  kubectl -n raaga delete secret artio-unity >/dev/null 2>&1 || true
  kubectl -n raaga create secret generic artio-unity --from-literal=CATALOG_URI="$CATALOG_URI" \
    --from-literal=DATABRICKS_CATALOG="$DATABRICKS_CATALOG" --from-literal=OAUTH_URI="$OAUTH_URI" \
    --from-literal=CATALOG_SCOPE="$CATALOG_SCOPE" >/dev/null
else
  kubectl -n raaga create secret generic artio-polaris --from-literal=POLARIS_CLIENT_ID="${POLARIS_CREDENTIAL%%:*}" --from-literal=POLARIS_CLIENT_SECRET="${POLARIS_CREDENTIAL#*:}" >/dev/null
fi
kubectl -n raaga delete configmap artio-target artio-iceberg-config >/dev/null 2>&1 || true
kubectl -n raaga create configmap artio-target --from-literal=AWS_REGION="$AWS_REGION" --from-literal=SNOOK_CLOUD_BUCKET="$SNOOK_CLOUD_BUCKET" \
  --from-literal=SNOOK_ADLS_ACCOUNT="$SNOOK_ADLS_ACCOUNT" --from-literal=SNOOK_ADLS_CONTAINER="${SNOOK_ADLS_CONTAINER:-lake}" >/dev/null
kubectl -n raaga create configmap artio-iceberg-config --from-file=iceberg.yaml="$D/cloud/artio/$DIR/iceberg.yaml" >/dev/null
kubectl -n raaga delete job artio-iceberg >/dev/null 2>&1 || true
sed "s|REPLACE_IMAGE|$ACR_LOGIN_SERVER/artio-drd:demo|" "$D/cloud/artio/$DIR/job.yaml" | kubectl apply -f - >/dev/null
echo "job artio-iceberg started $(date -u +%H:%M:%SZ)"
for _ in $(seq 1 60); do kubectl -n raaga get pods -l app=artio-iceberg -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running\|Succeeded\|Failed" && break; sleep 5; done
kubectl -n raaga logs -f job/artio-iceberg 2>&1 | cut -c1-200
kubectl -n raaga get job artio-iceberg -o jsonpath='job: succeeded={.status.succeeded} failed={.status.failed} start={.status.startTime} end={.status.completionTime}'; echo
