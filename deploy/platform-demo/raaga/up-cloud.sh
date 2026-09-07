#!/bin/sh
# This machine's agent against the Raaga master and bus on the cluster:
# outbound only, through two kubectl port-forwards — the bus for the agent,
# the master's API for the console and register.py. The master, scheduler
# and outcome consumer run on the cluster (cloud/aws/deploy.sh); the local
# ones must be down (raaga/down.sh). Ingestion and the estate keep running
# here, in environment platform-demo; the ETL jobs go to aws-eks.
#
#   . vault/env.sh cloud/aws && . vault/env.sh cloud/azure && raaga/up-cloud.sh
#
# Every cloud the ingestions land in is sourced first: the runs this agent
# starts inherit its environment, and the ADLS identity (AZURE_*) is read
# from there by snook-extract and snook-load, the way the AWS keys are.
set -eu
cd "$(dirname "$0")"
HERE=$(pwd); DEMO=$(cd .. && pwd); RAAGA=${RAAGA_REPO:-$DEMO/../../../raaga}
VENV=${RAAGA_VENV:-$RAAGA/.venv}
PP=${RAAGA_PYTHONPATH:-$RAAGA/master/src:$RAAGA/agent/src:$RAAGA/libs/raaga_core/src:$RAAGA/libs/raaga_identity/src:$RAAGA/libs/raaga_kafka/src:$RAAGA/libs/raaga_calendar/src:$RAAGA/libs/raaga_secrets/src:$RAAGA/libs/raaga_storage/src:$RAAGA/tools:$RAAGA}
ST="$DEMO/.state/raaga"; mkdir -p "$ST/logs" "$ST/agent-logs"
CLUSTER="${CLUSTER:-snook-demo}"
aws eks update-kubeconfig --region "${AWS_REGION:?}" --name "$CLUSTER" >/dev/null
# A stale pid file (the forward died with the pod it was attached to) must
# not stop the restart: the kill is allowed to find nothing.
for p in bus api; do [ -f "$ST/forward-$p.pid" ] && { kill "$(cat "$ST/forward-$p.pid")" 2>/dev/null || true; }; rm -f "$ST/forward-$p.pid"; done
[ -f "$ST/agent.pid" ] && { kill "$(cat "$ST/agent.pid")" 2>/dev/null || true; }
nohup kubectl -n raaga port-forward svc/raaga-bus 5439:5432 > "$ST/logs/forward-bus.log" 2>&1 & echo $! > "$ST/forward-bus.pid"
nohup kubectl -n raaga port-forward svc/raaga-master-api 8080:8080 > "$ST/logs/forward-api.log" 2>&1 & echo $! > "$ST/forward-api.pid"
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 && break; sleep 1; done
# The bus DSN as the cluster's secret holds it, re-addressed to the forward.
DSN=$(kubectl -n raaga get secret raaga-bus-database -o jsonpath='{.data.dsn}' | base64 -d | sed 's#@raaga-bus.raaga.svc.cluster.local:5432#@127.0.0.1:5439#')
( export PYTHONPATH="$PP" RAAGA_TENANT_ID=xogta RAAGA_REPOSITORY_ROOT="$RAAGA" \
    RAAGA_TRANSPORT=postgres RAAGA_BUS_DATABASE="$DSN" RAAGA_BUS_LABEL=PostgreSQL \
    RAAGA_AUTH_MODE=header RAAGA_JSON_LOGGING=true \
    RAAGA_AGENT_ID=mac-host-agent RAAGA_PROJECT_ID=retail-banking RAAGA_CHILD_AIRFLOW_REF=none \
    RAAGA_TARGET_ENVIRONMENTS=platform-demo RAAGA_STATE_DATABASE="$ST/agent-cloud.db" \
    RAAGA_AGENT_LOG_DIRECTORY="$ST/agent-logs" RAAGA_HEARTBEAT_SECONDS=5 RAAGA_MANAGED_RUNTIMES=
  nohup "$VENV/bin/python" -m raaga_agent > "$ST/logs/agent.log" 2>&1 & echo $! > "$ST/agent.pid" )
curl -s http://127.0.0.1:8080/health/ready; echo
echo "master on the cluster at :8080 (forwarded — the console, register.py and every driver see it where the local one was); bus at :5439 (forwarded); this machine's agent mac-host-agent in platform-demo; logs in $ST/logs"
