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
# secret_password NAME: the password in Secret NAME, made the first time.
secret_password() {
  kubectl -n $NS get secret "$1" >/dev/null 2>&1 ||
    kubectl -n $NS create secret generic "$1" --from-literal=password="$(openssl rand -hex 16)" >/dev/null
  kubectl -n $NS get secret "$1" -o jsonpath='{.data.password}' | base64 -d
}
# Three logins. The bootstrap superuser's password only starts PostgreSQL;
# the network refuses that login (k8s/bus-postgres.yaml). The master's role
# owns the database, the agents' holds rows (k8s/bus-roles.sql).
BOOT_PW=$(secret_password artio-orchestra-bus-database)
# A bus from before the roles kept the shared login's DSN beside it: gone.
if [ -n "$(kubectl -n $NS get secret artio-orchestra-bus-database -o jsonpath='{.data.dsn}')" ]; then
  kubectl -n $NS create secret generic artio-orchestra-bus-database --from-literal=password="$BOOT_PW" --dry-run=client -o yaml | kubectl replace -f - >/dev/null
fi
unset BOOT_PW
MASTER_PW=$(secret_password artio-orchestra-bus-master-role)
AGENT_PW=$(secret_password artio-orchestra-bus-agent-role)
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
# arrives on, and the public address when there is one. bus-renew.sh issues
# it from a CA that stays the same across renewals, reissues it when this
# list changes or it nears expiry, and rotates the CA with an overlap in
# which both are trusted (bus-cert.sh). The master and the agents read the
# bundle from the Secret artio-orchestra-bus-ca (the charts' postgresTls
# option mounts it); between deploys, bus-renew.sh alone renews.
SANS="DNS:$BUS,DNS:artio-orchestra-bus.artio-orchestra.svc,DNS:artio-orchestra-bus,DNS:localhost,IP:127.0.0.1${PUBLIC_HOST:+,DNS:$PUBLIC_HOST}"
BUS_SANS="$SANS" "$D/cloud/aws/bus-renew.sh"
# Each DSN verifies the server against the bundle its chart mounts
# (postgresTls in master-values.yaml and agent-values.yaml). The master's
# state, its registry and its end of the bus are one database, the master's.
CA_PATH=/var/run/artio-orchestra/postgres-ca/ca.crt
MASTER_DSN="postgresql://artio_orchestra_master:$MASTER_PW@$BUS:5432/artio-orchestra?sslmode=verify-full&sslrootcert=$CA_PATH"
AGENT_DSN="postgresql://artio_orchestra_agent:$AGENT_PW@$BUS:5432/artio-orchestra?sslmode=verify-full&sslrootcert=$CA_PATH"
MASTER_DSN_BEFORE=$(kubectl -n $NS get secret artio-orchestra-master-postgres -o jsonpath='{.data.dsn}' 2>/dev/null || true)
AGENT_DSN_BEFORE=$(kubectl -n $NS get secret artio-orchestra-bus-agent -o jsonpath='{.data.dsn}' 2>/dev/null || true)
apply_secret artio-orchestra-master-postgres --from-literal=dsn="$MASTER_DSN"
apply_secret artio-orchestra-master-bus --from-literal=dsn="$MASTER_DSN"
apply_secret artio-orchestra-bus-agent --from-literal=dsn="$AGENT_DSN"
# Secrets of the single shared login this replaces.
kubectl -n $NS delete secret artio-orchestra-master-registry --ignore-not-found >/dev/null
# The notification delivery wants at least one channel, so it gets an inert one.
apply_secret artio-orchestra-notification-webhooks --from-literal=webhooks.json='{"demo":"http://artio-orchestra-bus.artio-orchestra.svc.cluster.local:9/"}'
HBA_BEFORE=$(kubectl -n $NS get configmap artio-orchestra-bus-hba -o jsonpath='{.data}' 2>/dev/null || true)
kubectl apply -f "$D/cloud/aws/k8s/bus-postgres.yaml"
if [ -n "$HBA_BEFORE" ] && [ "$HBA_BEFORE" != "$(kubectl -n $NS get configmap artio-orchestra-bus-hba -o jsonpath='{.data}')" ]; then
  kubectl -n $NS rollout restart deployment/artio-orchestra-bus >/dev/null
fi
kubectl -n $NS rollout status deployment/artio-orchestra-bus --timeout=180s
# bus_psql ARGS...: psql in the bus's pod, as the bootstrap login over the
# local socket; the script comes on stdin.
bus_psql() { kubectl -n $NS exec -i deployment/artio-orchestra-bus -c postgres -- psql -X -q -U artio-orchestra -d artio-orchestra -v ON_ERROR_STOP=1 "$@"; }
{ printf '\\set master_password %s\n\\set agent_password %s\n' "$MASTER_PW" "$AGENT_PW"; cat "$D/cloud/aws/k8s/bus-roles.sql"; } | bus_psql >/dev/null
echo "bus roles: artio_orchestra_master (owner), artio_orchestra_agent"
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/master-values.yaml" > /tmp/artio-orchestra-master-values.yaml
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/agent-values.yaml" > /tmp/artio-orchestra-agent-values.yaml
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/master" >/dev/null 2>&1 || true
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/agent" >/dev/null 2>&1 || true
# A process reads its DSN at start: a release already running when its
# DSN changed (the move from the shared login to the roles) is restarted.
restart_if_changed() {
  [ "$1" = "$(kubectl -n $NS get secret "$2" -o jsonpath='{.data.dsn}')" ] ||
    kubectl -n $NS rollout restart deployment -l "app.kubernetes.io/instance=$3" >/dev/null 2>&1 || true
}
helm upgrade --install artio-orchestra-master "$ARTIO_ORCHESTRA/deploy/helm/master" -n artio-orchestra -f /tmp/artio-orchestra-master-values.yaml --wait --timeout 10m
restart_if_changed "$MASTER_DSN_BEFORE" artio-orchestra-master-postgres artio-orchestra-master
kubectl -n $NS rollout status deployment -l app.kubernetes.io/instance=artio-orchestra-master --timeout=10m >/dev/null 2>&1 || true
# The master has made every table, the agents' journal among them; the
# agents' role gets its rows (artio-orchestra's deploy/postgres/bus-agent-grants.sql).
for _ in $(seq 1 60); do
  [ "$(echo "SELECT to_regclass('agent_consumer_retries') IS NOT NULL" | bus_psql -tA)" = t ] && break; sleep 5
done
bus_psql -v agent_role=artio_orchestra_agent < "$ARTIO_ORCHESTRA/deploy/postgres/bus-agent-grants.sql" >/dev/null
echo "bus grants: artio_orchestra_agent may claim work, keep its journal and report outcomes"
helm upgrade --install artio-orchestra-agent "$ARTIO_ORCHESTRA/deploy/helm/agent" -n artio-orchestra -f /tmp/artio-orchestra-agent-values.yaml --wait --timeout 10m
restart_if_changed "$AGENT_DSN_BEFORE" artio-orchestra-bus-agent artio-orchestra-agent
rm -f /tmp/artio-orchestra-master-values.yaml /tmp/artio-orchestra-agent-values.yaml
kubectl -n artio-orchestra get pods
echo "master API: kubectl -n artio-orchestra port-forward svc/artio-orchestra-master-api 8090:8080   bus: kubectl -n artio-orchestra port-forward svc/artio-orchestra-bus 5439:5432"
