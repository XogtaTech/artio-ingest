#!/bin/sh
# Raaga on EKS for the demo: push the images, apply the namespace, the storage
# class and the bus, make the secrets the charts read by name, install the
# master and the agent. Idempotent. Reads the demo user's credentials and the
# region from the estate's Vault; prints no secret.
#
#   . vault/env.sh cloud/aws && cloud/aws/deploy.sh        (PUSH=0 to leave the images alone)
set -eu
D=$(cd "$(dirname "$0")/../.." && pwd); RAAGA="$D/../../../raaga"
: "${AWS_REGION:?}" "${AWS_ACCESS_KEY_ID:?}" "${AWS_SECRET_ACCESS_KEY:?}"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text); REG="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
CLUSTER="${CLUSTER:-snook-demo}"
aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REG" >/dev/null
# The nodes are x86; this machine may not be. Every image is built for
# linux/amd64 before it is pushed (see the Dockerfiles' --platform).
push() { docker tag "$1" "$REG/$2:demo"; docker push -q "$REG/$2:demo" >/dev/null && echo "pushed $REG/$2:demo"; }
# PUSH=0 skips the images, for a change to the charts or the values alone.
if [ "${PUSH:-1}" = 1 ]; then push raaga-master:demo raaga-master; push raaga-agent-snook:demo raaga-agent; push snook-etl:local snook-etl; fi
aws eks update-kubeconfig --region "$AWS_REGION" --name "$CLUSTER" >/dev/null
kubectl apply -f "$D/cloud/aws/k8s/namespace-and-storage.yaml"
if ! kubectl -n raaga get secret raaga-bus-database >/dev/null 2>&1; then
  PW=$(openssl rand -hex 16)
  kubectl -n raaga create secret generic raaga-bus-database --from-literal=password="$PW" \
    --from-literal=dsn="postgresql://raaga:$PW@raaga-bus.raaga.svc.cluster.local:5432/raaga"
fi
# The registry and state share the bus's Postgres; the notification delivery
# wants at least one channel, so it gets an inert one.
DSN=$(kubectl -n raaga get secret raaga-bus-database -o jsonpath='{.data.dsn}' | base64 -d)
kubectl -n raaga get secret raaga-master-registry >/dev/null 2>&1 || kubectl -n raaga create secret generic raaga-master-registry --from-literal=dsn="$DSN"
kubectl -n raaga delete secret raaga-notification-webhooks >/dev/null 2>&1; kubectl -n raaga create secret generic raaga-notification-webhooks --from-literal=webhooks.json='{"demo":"http://raaga-bus.raaga.svc.cluster.local:9/"}'
kubectl apply -f "$D/cloud/aws/k8s/bus-postgres.yaml"
kubectl -n raaga rollout status deployment/raaga-bus --timeout=180s
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/master-values.yaml" > /tmp/raaga-master-values.yaml
sed "s/REPLACE_ACCOUNT/$ACCOUNT/g; s/REPLACE_REGION/$AWS_REGION/g" "$D/cloud/aws/agent-values.yaml" > /tmp/raaga-agent-values.yaml
helm dependency build "$RAAGA/deploy/helm/master" >/dev/null 2>&1 || true
helm dependency build "$RAAGA/deploy/helm/agent" >/dev/null 2>&1 || true
helm upgrade --install raaga-master "$RAAGA/deploy/helm/master" -n raaga -f /tmp/raaga-master-values.yaml --wait --timeout 10m
helm upgrade --install raaga-agent "$RAAGA/deploy/helm/agent" -n raaga -f /tmp/raaga-agent-values.yaml --wait --timeout 10m
rm -f /tmp/raaga-master-values.yaml /tmp/raaga-agent-values.yaml
kubectl -n raaga get pods
echo "master API: kubectl -n raaga port-forward svc/raaga-master-api 8090:8080   bus: kubectl -n raaga port-forward svc/raaga-bus 5439:5432"
