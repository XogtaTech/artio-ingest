#!/bin/sh
# Artio Orchestra on EKS for the demo: push the images, apply the namespace, the storage
# class and the bus, make the secrets the charts read by name, install the
# master and the agent. Idempotent. Reads the demo user's credentials and the
# region from the estate's Vault; prints no secret.
#
#   . vault/env.sh cloud/aws && cloud/aws/deploy.sh        (PUSH=0 to leave the images alone)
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
if ! kubectl -n artio-orchestra get secret artio-orchestra-bus-database >/dev/null 2>&1; then
  PW=$(openssl rand -hex 16)
  kubectl -n artio-orchestra create secret generic artio-orchestra-bus-database --from-literal=password="$PW" \
    --from-literal=dsn="postgresql://artio-orchestra:$PW@artio-orchestra-bus.artio-orchestra.svc.cluster.local:5432/artio-orchestra"
fi
# The registry and state share the bus's Postgres; the notification delivery
# wants at least one channel, so it gets an inert one.
DSN=$(kubectl -n artio-orchestra get secret artio-orchestra-bus-database -o jsonpath='{.data.dsn}' | base64 -d)
kubectl -n artio-orchestra get secret artio-orchestra-master-registry >/dev/null 2>&1 || kubectl -n artio-orchestra create secret generic artio-orchestra-master-registry --from-literal=dsn="$DSN"
kubectl -n artio-orchestra delete secret artio-orchestra-notification-webhooks >/dev/null 2>&1; kubectl -n artio-orchestra create secret generic artio-orchestra-notification-webhooks --from-literal=webhooks.json='{"demo":"http://artio-orchestra-bus.artio-orchestra.svc.cluster.local:9/"}'
kubectl apply -f "$D/cloud/aws/k8s/bus-postgres.yaml"
kubectl -n artio-orchestra rollout status deployment/artio-orchestra-bus --timeout=180s
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/master-values.yaml" > /tmp/artio-orchestra-master-values.yaml
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/agent-values.yaml" > /tmp/artio-orchestra-agent-values.yaml
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/master" >/dev/null 2>&1 || true
helm dependency build "$ARTIO_ORCHESTRA/deploy/helm/agent" >/dev/null 2>&1 || true
helm upgrade --install artio-orchestra-master "$ARTIO_ORCHESTRA/deploy/helm/master" -n artio-orchestra -f /tmp/artio-orchestra-master-values.yaml --wait --timeout 10m
helm upgrade --install artio-orchestra-agent "$ARTIO_ORCHESTRA/deploy/helm/agent" -n artio-orchestra -f /tmp/artio-orchestra-agent-values.yaml --wait --timeout 10m
rm -f /tmp/artio-orchestra-master-values.yaml /tmp/artio-orchestra-agent-values.yaml
kubectl -n artio-orchestra get pods
echo "master API: kubectl -n artio-orchestra port-forward svc/artio-orchestra-master-api 8090:8080   bus: kubectl -n artio-orchestra port-forward svc/artio-orchestra-bus 5439:5432"
