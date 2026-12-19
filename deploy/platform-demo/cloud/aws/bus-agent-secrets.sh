#!/bin/sh
# The bus secrets for an agent in another cluster (GKE, AKS): its DSN to the
# EKS bus's public address with sslmode=verify-full, and the bus's CA bundle,
# made in the namespace artio-orchestra of the cluster KUBECONFIG names. The
# DSN is the agents' role (k8s/bus-roles.sql), which can claim work and
# report outcomes and nothing more; the master's and the bootstrap logins
# never leave EKS. Reads the password and the bundle from the EKS cluster
# (kubeconfig $1). Refuses unless the bus is public and its certificate names
# the address the agent will use.
#
# Run it again whenever bus-renew.sh says the bundle changed (a CA rotation):
# the bundle carries the old and the new CA through the overlap.
#
#   KUBECONFIG=<target> cloud/aws/bus-agent-secrets.sh <eks kubeconfig>
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); EKS_KUBE=${1:?usage: bus-agent-secrets.sh EKS_KUBECONFIG}
HOST=${ARTIO_ORCHESTRA_BUS_PUBLIC_HOST:-$(cat "$D/.state/artio-orchestra/bus-public.host" 2>/dev/null || true)}
[ -n "$HOST" ] || { echo "no public bus: run cloud/aws/deploy.sh with BUS_PUBLIC=1 and BUS_SOURCE_RANGES, or set ARTIO_ORCHESTRA_BUS_PUBLIC_HOST" >&2; exit 2; }
eks() { kubectl --kubeconfig "$EKS_KUBE" -n artio-orchestra "$@"; }
SANS=$(eks get secret artio-orchestra-bus-tls -o jsonpath='{.metadata.annotations.artio-orchestra/sans}')
case ",$SANS," in
  *",DNS:$HOST,"*|*",IP:$HOST,"*) ;;
  *) echo "the bus's certificate does not name $HOST; run cloud/aws/deploy.sh with BUS_PUBLIC=1 first" >&2; exit 2 ;;
esac
PW=$(eks get secret artio-orchestra-bus-agent-role -o jsonpath='{.data.password}' | base64 -d)
CA=$(eks get secret artio-orchestra-bus-ca -o jsonpath='{.data.ca\.crt}' | base64 -d)
[ -n "$PW" ] && [ -n "$CA" ] || { echo "the EKS bus has no agent role or CA Secret; run cloud/aws/deploy.sh" >&2; exit 2; }
# Through a load balancer the connection is dropped when idle; keepalives
# keep it, and the agent does not find it dead an hour later (finding 71).
DSN="postgresql://artio_orchestra_agent:$PW@$HOST:5432/artio-orchestra?sslmode=verify-full&sslrootcert=/var/run/artio-orchestra/postgres-ca/ca.crt&keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3"
kubectl get namespace artio-orchestra >/dev/null 2>&1 || kubectl create namespace artio-orchestra
kubectl -n artio-orchestra create secret generic artio-orchestra-bus-agent --from-literal=dsn="$DSN" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n artio-orchestra create secret generic artio-orchestra-bus-ca --from-literal=ca.crt="$CA" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# The DSN this cluster held before, without TLS, is not left behind.
kubectl -n artio-orchestra delete secret artio-orchestra-bus-database --ignore-not-found >/dev/null
echo "bus secrets for an agent at $HOST (verify-full)"
