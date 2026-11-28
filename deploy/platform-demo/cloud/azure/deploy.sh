#!/bin/sh
# The third cloud, from this machine: Polaris (with its Postgres) and the
# Artio Orchestra agent on AKS, the agent's image in the registry, the artio_demo
# catalog on the ADLS container, a principal for the platform, and that
# principal's credential into the estate's Vault. Idempotent. Reads the
# Azure secret and the AWS one (for the bus's address) from Vault; prints
# no secret. The kubeconfig is the cluster's admin one, from Vault.
#
#   . vault/env.sh cloud/azure && . vault/env.sh cloud/aws && cloud/azure/deploy.sh   (PUSH=0 leaves the image alone)
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO_ORCHESTRA="$D/../../../artio-orchestra"
: "${AKS_KUBECONFIG:?}" "${ACR_LOGIN_SERVER:?}" "${AZURE_TENANT_ID:?}" "${AZURE_CLIENT_ID:?}" "${AZURE_CLIENT_SECRET:?}" "${ARTIO_ADLS_ACCOUNT:?}"
CONTAINER="${ARTIO_ADLS_CONTAINER:-lake}"; PUBLIC="${POLARIS_PUBLIC_HOST:-artio-demo-polaris.eastus.cloudapp.azure.com}"
export KUBECONFIG="$AKS_KUBECONFIG"
kubectl get namespace artio-orchestra >/dev/null 2>&1 || kubectl create namespace artio-orchestra
# The image: the same agent image as EKS and GKE, built for this cloud's
# files. CLOUD=dbx from day 12 on — the pipelines and the catalogs file that
# name Unity Catalog. CLOUD=aks is the Polaris set of days 10 and 11.
if [ "${PUSH:-1}" = 1 ]; then
  # The Docker builder, not the container one: the base images are local.
  ( cd "$D/../../.." && docker buildx build --builder colima --platform linux/amd64 --load -q --build-arg CLOUD="${ARTIO_CLOUD:-dbx}" \
      -f artio-ingest/deploy/platform-demo/cloud/aws/agent.Dockerfile -t artio-orchestra-agent-artio:aks . >/dev/null )
  printf '%s' "$AZURE_CLIENT_SECRET" | docker login "$ACR_LOGIN_SERVER" -u "$AZURE_CLIENT_ID" --password-stdin >/dev/null 2>&1
  docker tag artio-orchestra-agent-artio:aks "$ACR_LOGIN_SERVER/artio-orchestra-agent:aks"; docker push -q "$ACR_LOGIN_SERVER/artio-orchestra-agent:aks" >/dev/null && echo "pushed $ACR_LOGIN_SERVER/artio-orchestra-agent:aks"
fi
# The catalog's secrets, made once and kept: Postgres's password, the realm's
# root credential (for bootstrap and for making the platform's principal).
kubectl -n artio-orchestra get secret polaris-db >/dev/null 2>&1 || kubectl -n artio-orchestra create secret generic polaris-db --from-literal=password="$(openssl rand -hex 16)"
if ! kubectl -n artio-orchestra get secret polaris-root >/dev/null 2>&1; then
  RS=$(openssl rand -hex 16)
  kubectl -n artio-orchestra create secret generic polaris-root --from-literal=clientId=root --from-literal=clientSecret="$RS" --from-literal=bootstrap="POLARIS,root,$RS"
fi
# The lake's identity for the pods (the agent's runs and Polaris itself).
kubectl -n artio-orchestra delete secret artio-azure >/dev/null 2>&1 || true
kubectl -n artio-orchestra create secret generic artio-azure --from-literal=AZURE_TENANT_ID="$AZURE_TENANT_ID" \
  --from-literal=AZURE_CLIENT_ID="$AZURE_CLIENT_ID" --from-literal=AZURE_CLIENT_SECRET="$AZURE_CLIENT_SECRET" \
  --from-literal=POLARIS_CREDENTIAL="${POLARIS_CREDENTIAL:-pending}"
kubectl -n artio-orchestra delete job polaris-bootstrap >/dev/null 2>&1 || true
kubectl apply -f "$D/cloud/azure/k8s/polaris.yaml"
kubectl -n artio-orchestra rollout status deployment/polaris-db --timeout=300s
kubectl -n artio-orchestra wait --for=condition=complete job/polaris-bootstrap --timeout=300s || { kubectl -n artio-orchestra logs job/polaris-bootstrap | tail -5; }
kubectl -n artio-orchestra rollout status deployment/polaris --timeout=300s
# The catalog and the platform's principal, through a port-forward (the
# public address takes a few minutes to answer by name).
kubectl -n artio-orchestra port-forward svc/polaris 18181:8181 >/dev/null 2>&1 & PF=$!; sleep 4
ROOT_ID=$(kubectl -n artio-orchestra get secret polaris-root -o jsonpath='{.data.clientId}' | base64 -d); ROOT_SECRET=$(kubectl -n artio-orchestra get secret polaris-root -o jsonpath='{.data.clientSecret}' | base64 -d)
OUT=$(POLARIS=http://127.0.0.1:18181 ROOT_ID="$ROOT_ID" ROOT_SECRET="$ROOT_SECRET" ACCOUNT="$ARTIO_ADLS_ACCOUNT" CONTAINER="$CONTAINER" TENANT="$AZURE_TENANT_ID" python3 - <<'PY'
import os, json, urllib.request, urllib.parse, urllib.error, sys
P=os.environ["POLARIS"]; H={"Polaris-Realm": "POLARIS"}
def call(m, path, body=None, tok=None, form=None):
    hdr=dict(H); data=None
    if form is not None: data=urllib.parse.urlencode(form).encode(); hdr["Content-Type"]="application/x-www-form-urlencoded"
    elif body is not None: data=json.dumps(body).encode(); hdr["Content-Type"]="application/json"
    if tok: hdr["Authorization"]="Bearer "+tok
    r=urllib.request.Request(P+path, method=m, data=data, headers=hdr)
    try:
        with urllib.request.urlopen(r, timeout=60) as x: t=x.read(); return x.status, (json.loads(t) if t else None)
    except urllib.error.HTTPError as e: return e.code, e.read().decode()[:300]
s,d=call("POST","/api/catalog/v1/oauth/tokens",form={"grant_type":"client_credentials","client_id":os.environ["ROOT_ID"],"client_secret":os.environ["ROOT_SECRET"],"scope":"PRINCIPAL_ROLE:ALL"})
if s!=200: sys.exit("token: %s %s" % (s,d))
tok=d["access_token"]
loc="abfss://%s@%s.dfs.core.windows.net/" % (os.environ["CONTAINER"], os.environ["ACCOUNT"])
# The base is the container itself: with a base under a path, Polaris
# expected every namespace directly under the container and refused the
# one it would have made (README finding 67).
s,d=call("POST","/api/management/v1/catalogs",{"catalog":{"name":"artio_demo","type":"INTERNAL","properties":{"default-base-location":loc},
      "storageConfigInfo":{"storageType":"AZURE","tenantId":os.environ["TENANT"],"allowedLocations":[loc]}}},tok)
print("catalog artio_demo:", "created" if s==201 else ("kept" if s==409 else "%s %s" % (s,d)), file=sys.stderr)
s,d=call("POST","/api/management/v1/principals",{"principal":{"name":"artio"},"credentialRotationRequired":False},tok)
if s==201:
    cred=d["credentials"]["clientId"]+":"+d["credentials"]["clientSecret"]
elif s==409:
    # Its secret was shown once, at creation; root may not rotate another
    # principal's credential, so the principal is made again.
    s2,d2=call("DELETE","/api/management/v1/principals/artio",None,tok)
    if s2 not in (204,200): sys.exit("principal exists and could not be removed: %s %s" % (s2,d2))
    s,d=call("POST","/api/management/v1/principals",{"principal":{"name":"artio"},"credentialRotationRequired":False},tok)
    if s!=201: sys.exit("principal: %s %s" % (s,d))
    cred=d["credentials"]["clientId"]+":"+d["credentials"]["clientSecret"]
else: sys.exit("principal: %s %s" % (s,d))
print("principal artio: created", file=sys.stderr)
for path,body in (("/api/management/v1/principal-roles",{"principalRole":{"name":"artio"}}),
                  ("/api/management/v1/catalogs/artio_demo/catalog-roles",{"catalogRole":{"name":"artio_all"}})):
    s,d=call("POST",path,body,tok); assert s in (201,409), (path,s,d)
s,d=call("PUT","/api/management/v1/principals/artio/principal-roles",{"principalRole":{"name":"artio"}},tok); assert s in (201,204,200), (s,d)
s,d=call("PUT","/api/management/v1/principal-roles/artio/catalog-roles/artio_demo",{"catalogRole":{"name":"artio_all"}},tok); assert s in (201,204,200), (s,d)
s,d=call("PUT","/api/management/v1/catalogs/artio_demo/catalog-roles/artio_all/grants",{"grant":{"type":"catalog","privilege":"CATALOG_MANAGE_CONTENT"}},tok); assert s in (201,204,200), (s,d)
print("grants: CATALOG_MANAGE_CONTENT on artio_demo to the artio principal", file=sys.stderr)
print(cred)
PY
); kill $PF 2>/dev/null || true
CRED="$OUT"
# Into Vault, beside the Azure secret: what the tools read.
. "$D/.state/vault/root.env"; export VAULT_ROOT_TOKEN VAULT_ADDR="${VAULT_ADDR:-http://127.0.0.1:${VAULT_PORT:-18300}}"
python3 - "$CRED" "$PUBLIC" <<'PY'
import os, sys, json, urllib.request
cred, public = sys.argv[1:3]; addr=os.environ["VAULT_ADDR"]; tok=os.environ["VAULT_ROOT_TOKEN"]
def get():
    r=urllib.request.Request(addr+"/v1/secret/data/artio/cloud/azure", headers={"X-Vault-Token": tok})
    with urllib.request.urlopen(r, timeout=30) as x: return json.load(x)["data"]["data"]
d=get(); uri="http://%s:8181/api/catalog" % public
d.update({"POLARIS_URI": uri, "POLARIS_CREDENTIAL": cred,
          "CATALOG_PROPS": "warehouse=artio_demo,credential=%s,scope=PRINCIPAL_ROLE:ALL,oauth2-server-uri=%s/v1/oauth/tokens" % (cred, uri)})
r=urllib.request.Request(addr+"/v1/secret/data/artio/cloud/azure", method="POST", data=json.dumps({"data": d}).encode(),
                         headers={"X-Vault-Token": tok, "Content-Type": "application/json"})
with urllib.request.urlopen(r, timeout=30) as x: pass
print("vault: POLARIS_URI, POLARIS_CREDENTIAL, CATALOG_PROPS written to secret/artio/cloud/azure")
PY
kubectl -n artio-orchestra create secret generic artio-azure --dry-run=client -o yaml --from-literal=AZURE_TENANT_ID="$AZURE_TENANT_ID" \
  --from-literal=AZURE_CLIENT_ID="$AZURE_CLIENT_ID" --from-literal=AZURE_CLIENT_SECRET="$AZURE_CLIENT_SECRET" \
  --from-literal=POLARIS_CREDENTIAL="$CRED" | kubectl apply -f - >/dev/null
# The bus: the EKS bus's DSN with its public address in place of the cluster one.
[ -n "${ARTIO_ORCHESTRA_BUS_PUBLIC_HOST:-}" ] || ARTIO_ORCHESTRA_BUS_PUBLIC_HOST=$(cat "$D/.state/artio-orchestra/bus-public.host" 2>/dev/null || true)
[ -n "$ARTIO_ORCHESTRA_BUS_PUBLIC_HOST" ] || { echo "set ARTIO_ORCHESTRA_BUS_PUBLIC_HOST to the EKS bus's public address (cloud/aws/k8s/bus-public.yaml)" >&2; exit 2; }
EKS_KUBE="$D/.state/vault/eks.kubeconfig"
aws eks update-kubeconfig --region "${AWS_REGION:?}" --name artio-demo --kubeconfig "$EKS_KUBE" >/dev/null
DSN=$(kubectl --kubeconfig "$EKS_KUBE" -n artio-orchestra get secret artio-orchestra-bus-database -o jsonpath='{.data.dsn}' | base64 -d)
DSN=$(printf '%s' "$DSN" | sed "s|@artio-orchestra-bus.artio-orchestra.svc.cluster.local:5432|@$ARTIO_ORCHESTRA_BUS_PUBLIC_HOST:5432|")
# Through a load balancer the connection is dropped when idle; keepalives
# keep it, and the agent does not find it dead an hour later (finding 71).
case "$DSN" in *keepalives*) ;; *\?*) DSN="$DSN&keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3" ;; *) DSN="$DSN?keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3" ;; esac
kubectl -n artio-orchestra delete secret artio-orchestra-bus-database >/dev/null 2>&1 || true
kubectl -n artio-orchestra create secret generic artio-orchestra-bus-database --from-literal=dsn="$DSN"
sed "s|REPLACE_ACR|$ACR_LOGIN_SERVER|g" "$D/cloud/azure/agent-values.yaml" > "$D/.state/vault/aks-agent-values.yaml"
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/agent" >/dev/null 2>&1 || true
helm upgrade --install artio-orchestra-agent "$ARTIO_ORCHESTRA/deploy/helm/agent" -n artio-orchestra -f "$D/.state/vault/aks-agent-values.yaml" --wait --timeout 15m
kubectl -n artio-orchestra get pods
echo "polaris: http://$PUBLIC:8181/api/catalog (in-cluster http://polaris.artio-orchestra.svc.cluster.local:8181/api/catalog)"
