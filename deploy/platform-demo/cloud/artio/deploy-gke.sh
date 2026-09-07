#!/bin/sh
# The replicator on GKE: build the image for the cluster and push it to
# Artifact Registry with the key as the registry password, write the
# kubeconfig from the key (no gcloud here), make the secret and the config,
# run the Job, follow its log. Reads both clouds' secrets from Vault; prints
# no secret.
#
#   cloud/artio/deploy-gke.sh          (PUSH=0 to leave the image alone)
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO="$D/../../../artio-dr"
# Both clouds' secrets, the source's (AWS) last so the generic names — the
# bucket the tables live in — are the source's.
# SOURCE=azure replicates from Polaris over ADLS instead (day 11); the
# Azure secret is read as well and the target cloud's last.
SOURCE="${SOURCE:-aws}"
[ "$SOURCE" = azure ] && . "$D/vault/env.sh" cloud/azure
. "$D/vault/env.sh" cloud/gcp
. "$D/vault/env.sh" cloud/aws
: "${GCP_PROJECT:?}" "${GOOGLE_APPLICATION_CREDENTIALS:?}" "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}" "${AWS_REGION:?}" "${SNOOK_CLOUD_BUCKET:?}" "${SNOOK_GCS_BUCKET:?}" "${GCP_BIGLAKE_CATALOG:?}"
REGION="${GCP_REGION:-us-central1}"; CLUSTER="${CLUSTER:-snook-demo}"
REG="$REGION-docker.pkg.dev/$GCP_PROJECT/snook-demo"
KUBE="$D/.state/vault/gke.kubeconfig"
python3 - "$REGION" "$CLUSTER" "$KUBE" <<'PY'
import os, sys, json, base64, time, subprocess, urllib.request, urllib.parse, tempfile
k=json.load(open(os.environ["GOOGLE_APPLICATION_CREDENTIALS"])); b64=lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode(); now=int(time.time())
hdr=b64(json.dumps({"alg":"RS256","typ":"JWT","kid":k["private_key_id"]}).encode())
claims=b64(json.dumps({"iss":k["client_email"],"scope":"https://www.googleapis.com/auth/cloud-platform","aud":k["token_uri"],"iat":now,"exp":now+3600}).encode())
with tempfile.NamedTemporaryFile("w",suffix=".pem",delete=False,dir=os.path.dirname(os.environ["GOOGLE_APPLICATION_CREDENTIALS"])) as f: os.chmod(f.name,0o600); f.write(k["private_key"]); pem=f.name
sig=subprocess.run(["openssl","dgst","-sha256","-sign",pem],input=f"{hdr}.{claims}".encode(),capture_output=True).stdout; os.unlink(pem)
data=urllib.parse.urlencode({"grant_type":"urn:ietf:params:oauth:grant-type:jwt-bearer","assertion":f"{hdr}.{claims}.{b64(sig)}"}).encode()
with urllib.request.urlopen(urllib.request.Request(k["token_uri"],data=data),timeout=30) as x: tok=json.load(x)["access_token"]
region, cluster, kube = sys.argv[1:4]
r=urllib.request.Request(f"https://container.googleapis.com/v1/projects/{k['project_id']}/locations/{region}/clusters/{cluster}",headers={"Authorization":"Bearer "+tok})
with urllib.request.urlopen(r,timeout=30) as x: c=json.load(x)
cfg={"apiVersion":"v1","kind":"Config","clusters":[{"name":"gke","cluster":{"server":"https://"+c["endpoint"],"certificate-authority-data":c["masterAuth"]["clusterCaCertificate"]}}],
     "users":[{"name":"sa","user":{"token":tok}}],"contexts":[{"name":"gke","context":{"cluster":"gke","user":"sa"}}],"current-context":"gke"}
fd=os.open(kube,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600); os.write(fd,json.dumps(cfg).encode()); os.close(fd)
print("kubeconfig for", c["name"], c["status"])
PY
export KUBECONFIG="$KUBE"
if [ "${PUSH:-1}" = 1 ]; then
  cat "$GOOGLE_APPLICATION_CREDENTIALS" | docker login -u _json_key --password-stdin "https://$REGION-docker.pkg.dev" >/dev/null
  # The binary is cross-compiled here and copied into the image: the Go
  # compiler under CPU emulation in buildx was seen to crash.
  ( cd "$ARTIO/artio-drd" && mkdir -p build && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' -o build/artio-drd-linux-amd64 ./cmd/artio-drd )
  docker buildx build --platform linux/amd64 --load -q -f "$ARTIO/artio-drd/Dockerfile" -t artio-drd:demo "$ARTIO/artio-drd" >/dev/null
  docker tag artio-drd:demo "$REG/artio-drd:demo"; docker push -q "$REG/artio-drd:demo" >/dev/null && echo "pushed $REG/artio-drd:demo"
fi
kubectl -n raaga delete secret artio-source-aws >/dev/null 2>&1 || true
kubectl -n raaga create secret generic artio-source-aws --from-literal=AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" --from-literal=AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" >/dev/null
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
kubectl -n raaga create configmap artio-iceberg-config --from-file=iceberg.yaml="$D/cloud/artio/gke/iceberg${CFG_SUFFIX}.yaml" >/dev/null
kubectl -n raaga delete job artio-iceberg >/dev/null 2>&1 || true
sed "s|REPLACE_IMAGE|$REG/artio-drd:demo|" "$D/cloud/artio/gke/job.yaml" | kubectl apply -f - >/dev/null
echo "job artio-iceberg started $(date -u +%H:%M:%SZ)"
for _ in $(seq 1 60); do kubectl -n raaga get pods -l app=artio-iceberg -o jsonpath='{.items[0].status.phase}' 2>/dev/null | grep -q "Running\|Succeeded\|Failed" && break; sleep 5; done
kubectl -n raaga logs -f job/artio-iceberg 2>&1 | cut -c1-200
kubectl -n raaga get job artio-iceberg -o jsonpath='job: succeeded={.status.succeeded} failed={.status.failed} start={.status.startTime} end={.status.completionTime}'; echo
