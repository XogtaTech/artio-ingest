#!/bin/sh
# This machine's agent against the Artio Orchestra master and bus on the cluster:
# outbound only, through two kubectl port-forwards — the bus for the agent,
# the master's API for the console and register.py. The master, scheduler
# and outcome consumer run on the cluster (cloud/aws/deploy.sh); the local
# ones must be down (artio-orchestra/down.sh). Ingestion and the estate keep running
# here, in environment platform-demo; the ETL jobs go to aws-eks.
#
#   . vault/env.sh cloud/aws && . vault/env.sh cloud/azure && artio-orchestra/up-cloud.sh
#
# Every cloud the ingestions land in is sourced first: the runs this agent
# starts inherit its environment, and the ADLS identity (AZURE_*) is read
# from there by artio-extract and artio-load, the way the AWS keys are.
set -eu
cd "$(dirname "$0")"
HERE=$(pwd); DEMO=$(cd .. && pwd); ARTIO_ORCHESTRA=${ARTIO_ORCHESTRA_REPO:-$DEMO/../../../artio-orchestra}
VENV=${ARTIO_ORCHESTRA_VENV:-$ARTIO_ORCHESTRA/.venv}
PP=${ARTIO_ORCHESTRA_PYTHONPATH:-$ARTIO_ORCHESTRA/master/src:$ARTIO_ORCHESTRA/agent/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_core/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_identity/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_kafka/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_calendar/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_secrets/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_storage/src:$ARTIO_ORCHESTRA/tools:$ARTIO_ORCHESTRA}
ST="$DEMO/.state/artio-orchestra"; mkdir -p "$ST/logs" "$ST/agent-logs"
CLUSTER="${CLUSTER:-artio-demo}"
aws eks update-kubeconfig --region "${AWS_REGION:?}" --name "$CLUSTER" >/dev/null
# A stale pid file (the forward died with the pod it was attached to) must
# not stop the restart: the kill is allowed to find nothing.
for p in bus api; do [ -f "$ST/forward-$p.pid" ] && { kill "$(cat "$ST/forward-$p.pid")" 2>/dev/null || true; }; rm -f "$ST/forward-$p.pid"; done
[ -f "$ST/agent.pid" ] && { kill "$(cat "$ST/agent.pid")" 2>/dev/null || true; }
"$HERE/forward-cloud.sh"
echo cloud > "$ST/mode"
# The bus DSN to the forward, verifying the bus's certificate (it names
# 127.0.0.1) against the CA bundle the cluster holds, as the agents' role
# (cloud/aws/k8s/bus-roles.sql), not the master's. It carries the password, so
# it reaches the agent as an owner-only file (NAME_FILE): the agent refuses
# it as a plain variable.
DSN_FILE="$ST/cloud-bus-dsn"; CA_FILE="$ST/cloud-bus-ca.pem"
kubectl -n artio-orchestra get secret artio-orchestra-bus-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "$CA_FILE"
[ -s "$CA_FILE" ] || { echo "the cluster has no bus CA (Secret artio-orchestra-bus-ca); run cloud/aws/deploy.sh" >&2; exit 2; }
PW=$(kubectl -n artio-orchestra get secret artio-orchestra-bus-agent-role -o jsonpath='{.data.password}' | base64 -d)
( umask 077; printf 'postgresql://artio_orchestra_agent:%s@127.0.0.1:5439/artio-orchestra?sslmode=verify-full&sslrootcert=%s\n' \
    "$PW" "$(printf '%s' "$CA_FILE" | sed 's/%/%25/g; s/ /%20/g')" > "$DSN_FILE" ); chmod 600 "$DSN_FILE"; unset PW
unset ARTIO_ORCHESTRA_BUS_DATABASE ARTIO_ORCHESTRA_JOURNAL_DATABASE
( export PYTHONPATH="$PP" ARTIO_ORCHESTRA_TENANT_ID=xogta ARTIO_ORCHESTRA_REPOSITORY_ROOT="$ARTIO_ORCHESTRA" \
    ARTIO_ORCHESTRA_TRANSPORT=postgres ARTIO_ORCHESTRA_BUS_DATABASE_FILE="$DSN_FILE" ARTIO_ORCHESTRA_BUS_LABEL=PostgreSQL \
    ARTIO_ORCHESTRA_AUTH_MODE=header ARTIO_ORCHESTRA_JSON_LOGGING=true \
    ARTIO_ORCHESTRA_AGENT_ID=mac-host-agent ARTIO_ORCHESTRA_PROJECT_ID=retail-banking ARTIO_ORCHESTRA_CHILD_AIRFLOW_REF=none \
    ARTIO_ORCHESTRA_TARGET_ENVIRONMENTS=platform-demo ARTIO_ORCHESTRA_JOURNAL_DATABASE_FILE="$DSN_FILE" \
    ARTIO_ORCHESTRA_AGENT_LOG_DIRECTORY="$ST/agent-logs" ARTIO_ORCHESTRA_HEARTBEAT_SECONDS=5 ARTIO_ORCHESTRA_MANAGED_RUNTIMES=
  nohup "$VENV/bin/python" -m artio_orchestra_agent > "$ST/logs/agent.log" 2>&1 & echo $! > "$ST/agent.pid" )
curl -s "http://127.0.0.1:${ARTIO_ORCHESTRA_PORT:-8080}/health/ready"; echo
echo "master on the cluster at :${ARTIO_ORCHESTRA_PORT:-8080} (forwarded — the console, register.py and every driver see it where the local one was); bus at :5439 (forwarded); this machine's agent mac-host-agent in platform-demo; logs in $ST/logs"
