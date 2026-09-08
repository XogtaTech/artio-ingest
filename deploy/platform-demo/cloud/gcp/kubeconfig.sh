#!/bin/sh
# Write a kubeconfig for the demo's GKE cluster from the service account's
# key — there is no gcloud and no gke-gcloud-auth-plugin on this machine, and
# the token it mints lasts an hour, so callers re-run this rather than cache.
# Prints no secret; the file is written 0600.
#
#   . vault/env.sh cloud/gcp && cloud/gcp/kubeconfig.sh   # -> .state/vault/gke.kubeconfig
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd)
: "${GCP_PROJECT:?}" "${GOOGLE_APPLICATION_CREDENTIALS:?}"
REGION="${GCP_REGION:-us-central1}"; CLUSTER="${CLUSTER:-snook-demo}"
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
echo "$KUBE"
