#!/bin/sh
# Artio Orchestra on EKS for the demo: push the images, apply the namespace, the storage
# class and the bus, make the secrets the charts read by name, install the
# master and the agent. Idempotent. Reads the demo user's credentials and the
# region from the estate's Vault; prints no secret.
#
#   . vault/env.sh cloud/aws && cloud/aws/deploy.sh        (PUSH=0 to leave the images alone)
#
# The bus is private by default: a ClusterIP Service, reached by the agent in
# the cluster and by this machine through kubectl port-forward. For agents
# in other clouds, BUS_PUBLIC=1 adds the NLB of k8s/bus-public.yaml, open
# only to BUS_SOURCE_RANGES (comma-separated CIDRs, required), and puts its
# address in the server's certificate. Every TCP session to the bus is TLS.
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); ARTIO_ORCHESTRA="$D/../../../artio-orchestra"
: "${AWS_REGION:?}" "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text); REG="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
CLUSTER="${CLUSTER:-artio-demo}"
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REG" >/dev/null
# The nodes are x86; this machine may not be. Every image is built for
# linux/amd64 before it is pushed (see the Dockerfiles' --platform).
push() { docker tag "$1" "$REG/$2:demo"; docker push -q "$REG/$2:demo" >/dev/null && echo "pushed $REG/$2:demo"; }
# PUSH=0 skips the images, for a change to the charts or the values alone.
if [ "${PUSH:-1}" = 1 ]; then push artio-orchestra-master:demo artio-orchestra-master; push artio-orchestra-agent-artio:demo artio-orchestra-agent; push artio-etl:local artio-etl; fi
aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER" >/dev/null
kubectl apply -f "$D/cloud/aws/k8s/namespace-and-storage.yaml"
NS=artio-orchestra; BUS=artio-orchestra-bus.artio-orchestra.svc.cluster.local
# apply_secret NAME ARGS...: create or replace a generic Secret.
apply_secret() { n=$1; shift; kubectl -n $NS create secret generic "$n" "$@" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
if ! kubectl -n $NS get secret artio-orchestra-bus-database >/dev/null 2>&1; then
  kubectl -n $NS create secret generic artio-orchestra-bus-database --from-literal=password="$(openssl rand -hex 16)" >/dev/null
fi
PW=$(kubectl -n $NS get secret artio-orchestra-bus-database -o jsonpath='{.data.password}' | base64 -d)
# The public listener: only on request, only to named peers.
PUBLIC_HOST=
if [ "${BUS_PUBLIC:-0}" = 1 ]; then
  : "${BUS_SOURCE_RANGES:?BUS_PUBLIC=1 needs BUS_SOURCE_RANGES, the egress CIDRs of the agents, comma-separated}"
  RANGES=
  for r in $(printf '%s' "$BUS_SOURCE_RANGES" | tr ',' ' '); do
    case "$r" in
      0.0.0.0/0|::/0) echo "BUS_SOURCE_RANGES: $r opens the bus to everyone; name the agents' networks" >&2; exit 2 ;;
      */*) ;;
      *) echo "BUS_SOURCE_RANGES: $r is not a CIDR" >&2; exit 2 ;;
    esac
    RANGES="${RANGES:+$RANGES, }\"$r\""
  done
  [ -n "$RANGES" ] || { echo "BUS_SOURCE_RANGES is empty" >&2; exit 2; }
  sed "s|REPLACE_SOURCE_RANGES|$RANGES|" "$D/cloud/aws/k8s/bus-public.yaml" | kubectl apply -f -
  for _ in $(seq 1 60); do
    PUBLIC_HOST=$(kubectl -n $NS get svc artio-orchestra-bus-public -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
    [ -n "$PUBLIC_HOST" ] && break; sleep 5
  done
  [ -n "$PUBLIC_HOST" ] || { echo "the bus's NLB has no address yet; run again" >&2; exit 1; }
  mkdir -p "$D/.state/artio-orchestra"; printf '%s\n' "$PUBLIC_HOST" > "$D/.state/artio-orchestra/bus-public.host"
else
  kubectl -n $NS delete service artio-orchestra-bus-public --ignore-not-found >/dev/null
  rm -f "$D/.state/artio-orchestra/bus-public.host"
fi
# The server's certificate: the cluster names, the loopback a port-forward
# arrives on, and the public address when there is one. Issued again (with a
# new CA) whenever that list changes; the CA's key exists only for the
# issuance. Agents read the CA from the Secret artio-orchestra-bus-ca.
SANS="DNS:$BUS,DNS:artio-orchestra-bus.artio-orchestra.svc,DNS:artio-orchestra-bus,DNS:localhost,IP:127.0.0.1${PUBLIC_HOST:+,DNS:$PUBLIC_HOST}"
TLS_ISSUED=0
if [ "$(kubectl -n $NS get secret artio-orchestra-bus-tls -o jsonpath='{.metadata.annotations.artio-orchestra/sans}' 2>/dev/null || true)" != "$SANS" ]; then
  T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
  openssl req -x509 -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 825 -subj "/CN=artio-orchestra bus CA" \
    -keyout "$T/ca.key" -out "$T/ca.crt" 2>/dev/null
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=$BUS" -keyout "$T/tls.key" -out "$T/tls.csr" 2>/dev/null
  printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature\n' "$SANS" > "$T/ext"
  openssl x509 -req -in "$T/tls.csr" -CA "$T/ca.crt" -CAkey "$T/ca.key" -CAcreateserial -days 825 -extfile "$T/ext" -out "$T/tls.crt" 2>/dev/null
  kubectl -n $NS create secret tls artio-orchestra-bus-tls --cert="$T/tls.crt" --key="$T/tls.key" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n $NS annotate secret artio-orchestra-bus-tls --overwrite "artio-orchestra/sans=$SANS" >/dev/null
  apply_secret artio-orchestra-bus-ca --from-file=ARTIO_ORCHESTRA_BUS_CA_PEM="$T/ca.crt"
  rm -rf "$T"; trap - EXIT; TLS_ISSUED=1
  echo "bus certificate issued for $SANS"
fi
# The DSNs. The agent's verifies the server against the CA (written to
# /tmp by the agent image's entrypoint, from the Secret artio-orchestra-bus-ca);
# the master's chart mounts the DSN alone, so the master encrypts in the
# cluster without a CA file. The registry and state share the bus's Postgres.
MASTER_DSN="postgresql://artio-orchestra:$PW@$BUS:5432/artio-orchestra?sslmode=require"
AGENT_DSN="postgresql://artio-orchestra:$PW@$BUS:5432/artio-orchestra?sslmode=verify-full&sslrootcert=/tmp/artio-orchestra-bus-ca.pem"
apply_secret artio-orchestra-bus-database --from-literal=password="$PW" --from-literal=dsn="$MASTER_DSN"
apply_secret artio-orchestra-master-registry --from-literal=dsn="$MASTER_DSN"
apply_secret artio-orchestra-bus-agent --from-literal=dsn="$AGENT_DSN"
# The notification delivery wants at least one channel, so it gets an inert one.
apply_secret artio-orchestra-notification-webhooks --from-literal=webhooks.json='{"demo":"http://artio-orchestra-bus.artio-orchestra.svc.cluster.local:9/"}'
kubectl apply -f "$D/cloud/aws/k8s/bus-postgres.yaml"
[ "$TLS_ISSUED" = 0 ] || kubectl -n $NS rollout restart deployment/artio-orchestra-bus >/dev/null
kubectl -n $NS rollout status deployment/artio-orchestra-bus --timeout=180s
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/master-values.yaml" > /tmp/artio-orchestra-master-values.yaml
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/agent-values.yaml" > /tmp/artio-orchestra-agent-values.yaml
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/master" >/dev/null 2>&1 || true
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/agent" >/dev/null 2>&1 || true
helm upgrade --install artio-orchestra-master "$ARTIO_ORCHESTRA/deploy/helm/master" -n artio-orchestra -f /tmp/artio-orchestra-master-values.yaml --wait --timeout 10m
helm upgrade --install artio-orchestra-agent "$ARTIO_ORCHESTRA/deploy/helm/agent" -n artio-orchestra -f /tmp/artio-orchestra-agent-values.yaml --wait --timeout 10m
rm -f /tmp/artio-orchestra-master-values.yaml /tmp/artio-orchestra-agent-values.yaml
kubectl -n artio-orchestra get pods
echo "master API: kubectl -n artio-orchestra port-forward svc/artio-orchestra-master-api 8090:8080   bus: kubectl -n artio-orchestra port-forward svc/artio-orchestra-bus 5439:5432"
