#!/bin/sh
# Raaga on this machine: the Master API, its scheduler and outcome consumer,
# and one Agent, all as host processes over the Postgres bus, so a job's
# command runs here — where snook-run, snook-etl and every service live.
#
#   ./deploy/platform-demo/raaga/up.sh      (writes pids to .state/raaga/)
#   ./deploy/platform-demo/raaga/down.sh
set -eu
cd "$(dirname "$0")"
HERE=$(pwd); DEMO=$(cd .. && pwd); RAAGA=${RAAGA_REPO:-$DEMO/../../../raaga}
# Raaga's own environment and source roots (the layout pyproject.toml maps),
# so nothing outside the repository is needed to run it.
VENV=${RAAGA_VENV:-$RAAGA/.venv}
PP=${RAAGA_PYTHONPATH:-$RAAGA/master/src:$RAAGA/agent/src:$RAAGA/libs/raaga_core/src:$RAAGA/libs/raaga_identity/src:$RAAGA/libs/raaga_kafka/src:$RAAGA/libs/raaga_calendar/src:$RAAGA/libs/raaga_secrets/src:$RAAGA/libs/raaga_storage/src:$RAAGA/tools:$RAAGA}
[ -x "$VENV/bin/python" ] || { echo "raaga/up.sh: $VENV is missing; create it with: python3 -m venv $RAAGA/.venv && $RAAGA/.venv/bin/pip install -e $RAAGA" >&2; exit 2; }
DSN=${RAAGA_DSN:-postgres://postgres:dev@127.0.0.1:5455/raaga}
ST="$DEMO/.state/raaga"; mkdir -p "$ST/logs" "$ST/agent-logs"
common() {
  export PYTHONPATH="$PP" RAAGA_TENANT_ID=xogta RAAGA_REPOSITORY_ROOT="$RAAGA" \
    RAAGA_TRANSPORT=postgres RAAGA_BUS_DATABASE="$DSN" RAAGA_BUS_LABEL=PostgreSQL \
    RAAGA_MASTER_STORAGE_BACKEND=postgres RAAGA_REGISTRY_POSTGRES_DSN="$DSN" \
    RAAGA_REGISTRY_DATABASE="$ST/master.db" RAAGA_STATE_DATABASE="$ST/master.db" \
    RAAGA_AUTH_MODE=header RAAGA_JSON_LOGGING=true RAAGA_SCHEDULER_POLL_SECONDS=2
}
common
"$VENV/bin/uvicorn" raaga_master.api:app --host 127.0.0.1 --port 8080 > "$ST/logs/master-api.log" 2>&1 & echo $! > "$ST/master-api.pid"
# The API creates the registry and bus tables; the others must not race it
# for CREATE TABLE, so each waits for the one before.
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 && break; sleep 1; done
"$VENV/bin/python" -m raaga_master scheduler > "$ST/logs/scheduler.log" 2>&1 & echo $! > "$ST/scheduler.pid"
sleep 3
"$VENV/bin/python" -m raaga_master outcome-consumer > "$ST/logs/outcome-consumer.log" 2>&1 & echo $! > "$ST/outcome-consumer.pid"
sleep 3
( export RAAGA_AGENT_ID=mac-host-agent RAAGA_PROJECT_ID=retail-banking RAAGA_CHILD_AIRFLOW_REF=none \
    RAAGA_TARGET_ENVIRONMENTS=platform-demo RAAGA_STATE_DATABASE="$ST/agent.db" \
    RAAGA_AGENT_LOG_DIRECTORY="$ST/agent-logs" RAAGA_HEARTBEAT_SECONDS=5 RAAGA_MANAGED_RUNTIMES=
  "$VENV/bin/python" -m raaga_agent > "$ST/logs/agent.log" 2>&1 & echo $! > "$ST/agent.pid" )
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 && break; sleep 1; done
curl -s http://127.0.0.1:8080/health/ready; echo
echo "master api :8080, scheduler, outcome-consumer, agent mac-host-agent (environment platform-demo); logs in $ST/logs"

# Keep the foreground while the processes run, so a supervisor that started
# this script owns their lifetime.
if [ "${RAAGA_UP_WAIT:-0}" = 1 ]; then wait; fi
exit 0

# The mode the estate reads: a local master, to be started again if it stops.
echo local > "$ST/mode"
