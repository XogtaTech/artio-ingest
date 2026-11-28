#!/bin/sh
# Artio Orchestra's agent on GKE for the demo: push the agent image (the one built for
# EKS, with artio-etl in it) to Artifact Registry, write a kubeconfig for the
# cluster from the service account's key — no gcloud on this machine —
# make the bus secret from the EKS bus's public address, install the agent
# chart. Idempotent. Reads the GCP secret and the AWS one from Vault; prints
# no secret.
#
#   . vault/env.sh cloud/gcp && cloud/gcp/deploy.sh
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO_ORCHESTRA="$D/../../../artio-orchestra"
: "${GCP_PROJECT:?}" "${GOOGLE_APPLICATION_CREDENTIALS:?}"
REGION="${GCP_REGION:-us-central1}"; CLUSTER="${CLUSTER:-artio-demo}"
REG="$REGION-docker.pkg.dev/$GCP_PROJECT/artio-demo"
SA=$(python3 -c "import json,os; print(json.load(open(os.environ['GOOGLE_APPLICATION_CREDENTIALS']))['client_email'])")
KUBE="$D/.state/vault/gke.kubeconfig"
# A token from the key, and the cluster's address and CA from the GKE API.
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
os.makedirs(os.path.dirname(kube),exist_ok=True); fd=os.open(kube,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600); os.write(fd,json.dumps(cfg).encode()); os.close(fd)
open(os.environ.get("TOKEN_OUT","/dev/null"),"w").write(tok)
print("kubeconfig for", c["name"], c["status"], "at", c["endpoint"])
PY
export KUBECONFIG="$KUBE"
# The image: Artifact Registry takes the key as a password.
if [ "${PUSH:-1}" = 1 ]; then
  cat "$GOOGLE_APPLICATION_CREDENTIALS" | docker login -u _json_key --password-stdin "https://$REGION-docker.pkg.dev" >/dev/null
  docker tag artio-orchestra-agent-artio:gke "$REG/artio-orchestra-agent:demo"; docker push -q "$REG/artio-orchestra-agent:demo" >/dev/null && echo "pushed $REG/artio-orchestra-agent:demo"
fi
kubectl get namespace artio-orchestra >/dev/null 2>&1 || kubectl create namespace artio-orchestra
# The bus: the EKS bus's DSN with its public address in place of the cluster one.
[ -n "${ARTIO_ORCHESTRA_BUS_PUBLIC_HOST:-}" ] || { echo "set ARTIO_ORCHESTRA_BUS_PUBLIC_HOST to the EKS bus's public address (cloud/aws/k8s/bus-public.yaml)" >&2; exit 2; }
EKS_KUBE="$D/.state/vault/eks.kubeconfig"
aws eks update-kubeconfig --region "${AWS_REGION:?}" --name artio-demo --kubeconfig "$EKS_KUBE" >/dev/null
DSN=$(kubectl --kubeconfig "$EKS_KUBE" -n artio-orchestra get secret artio-orchestra-bus-database -o jsonpath='{.data.dsn}' | base64 -d)
DSN=$(printf '%s' "$DSN" | sed "s|@artio-orchestra-bus.artio-orchestra.svc.cluster.local:5432|@$ARTIO_ORCHESTRA_BUS_PUBLIC_HOST:5432|")
# Through a load balancer the connection is dropped when idle; keepalives
# keep it, and the agent does not find it dead an hour later (finding 71).
case "$DSN" in *keepalives*) ;; *\?*) DSN="$DSN&keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3" ;; *) DSN="$DSN?keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3" ;; esac
kubectl -n artio-orchestra delete secret artio-orchestra-bus-database >/dev/null 2>&1 || true
kubectl -n artio-orchestra create secret generic artio-orchestra-bus-database --from-literal=dsn="$DSN"
sed "s|REPLACE_SA|$SA|g; s|REPLACE_REGION|$REGION|g; s|REPLACE_PROJECT|$GCP_PROJECT|g" "$D/cloud/gcp/agent-values.yaml" > "$D/.state/vault/gke-agent-values.yaml"
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/agent" >/dev/null 2>&1 || true
helm upgrade --install artio-orchestra-agent "$ARTIO_ORCHESTRA/deploy/helm/agent" -n artio-orchestra -f "$D/.state/vault/gke-agent-values.yaml" --wait --timeout 15m
kubectl -n artio-orchestra get pods
