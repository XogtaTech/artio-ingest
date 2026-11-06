#!/bin/sh
# Raaga for the GCP scale runs: the master (API, scheduler, outcome consumer)
# and this machine's agent run here, the registry in the local raaga-pg; the
# bus is the Postgres in the GKE cluster (scale-gcp/gke/bus.yaml), reached
# through a kubectl port-forward — an outbound connection from this machine,
# the only direction it ever connects. The GKE agent reaches the same bus
# inside the cluster.
#
#   scale-gcp/raaga/up.sh          (re)start everything, the forward first
#   scale-gcp/raaga/up.sh forward  reopen only the forward (it drops if the pod moves)
#   scale-gcp/raaga/down.sh
set -eu
H=$(cd "$(dirname "$0")/.." && pwd); DEMO=$(cd "$H/.." && pwd); RAAGA=$(cd "$DEMO/../../../raaga" && pwd)
VENV=${RAAGA_VENV:-$RAAGA/.venv}
PP="$RAAGA/master/src:$RAAGA/agent/src:$RAAGA/libs/raaga_core/src:$RAAGA/libs/raaga_identity/src:$RAAGA/libs/raaga_kafka/src:$RAAGA/libs/raaga_calendar/src:$RAAGA/libs/raaga_secrets/src:$RAAGA/libs/raaga_storage/src:$RAAGA/tools:$RAAGA"
ST="$H/.state/raaga"; mkdir -p "$ST/logs" "$ST/agent-logs"
export KUBECONFIG="$H/.state/gke/kubeconfig"
REGISTRY=${RAAGA_REGISTRY_DSN:-postgres://postgres:dev@127.0.0.1:5455/raaga}
BUSPORT=${RAAGA_BUS_FORWARD_PORT:-5439}

stop() { [ -f "$ST/$1.pid" ] && { kill "$(cat "$ST/$1.pid")" 2>/dev/null || true; }; rm -f "$ST/$1.pid"; }

forward() {
	stop forward-bus
	# A loop, so a forward that drops (the bus pod rescheduled, the API
	# connection reset) is reopened without anyone watching for it.
	( while :; do kubectl -n raaga port-forward svc/raaga-bus "$BUSPORT:5432" >>"$ST/logs/forward-bus.log" 2>&1; sleep 2; done ) &
	echo $! >"$ST/forward-bus.pid"
	for _ in $(seq 1 30); do nc -z 127.0.0.1 "$BUSPORT" 2>/dev/null && return 0; sleep 1; done
	echo "bus forward did not open; see $ST/logs/forward-bus.log" >&2; return 1
}

[ "${1:-}" = forward ] && { forward; exit 0; }
[ -x "$VENV/bin/python" ] || { echo "no Raaga venv at $VENV: python3 -m venv $VENV && $VENV/bin/pip install -e $RAAGA" >&2; exit 2; }
for p in master-api scheduler outcome-consumer agent; do stop "$p"; done
if [ -n "${RAAGA_BUS_DSN:-}" ]; then
	BUS=$RAAGA_BUS_DSN   # a rehearsal against a local bus, no cluster
else
	forward
	PW=$(kubectl -n raaga get secret raaga-bus-password -o jsonpath='{.data.password}' | base64 -d)
	BUS="postgres://raaga:$PW@127.0.0.1:$BUSPORT/raaga?sslmode=disable&keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3"
fi

common() {
	export PYTHONPATH="$PP" RAAGA_TENANT_ID=xogta RAAGA_REPOSITORY_ROOT="$RAAGA" \
		RAAGA_TRANSPORT=postgres RAAGA_BUS_DATABASE="$BUS" RAAGA_BUS_LABEL=PostgreSQL \
		RAAGA_MASTER_STORAGE_BACKEND=postgres RAAGA_REGISTRY_POSTGRES_DSN="$REGISTRY" \
		RAAGA_REGISTRY_DATABASE="$ST/master.db" RAAGA_STATE_DATABASE="$ST/master.db" \
		RAAGA_AUTH_MODE=header RAAGA_JSON_LOGGING=true RAAGA_SCHEDULER_POLL_SECONDS=2
	# Settings (environments, resources) need the administrator role, and in
	# header mode a role header counts only where it is declared trusted. The
	# API binds 127.0.0.1 and has one operator, the person at this machine,
	# which is the condition that declaration stands for.
	export RAAGA_ADMIN_ROLE=admin RAAGA_HEADER_TRUST=true
}
(
	common
	nohup "$VENV/bin/uvicorn" raaga_master.api:app --host 127.0.0.1 --port 8080 >"$ST/logs/master-api.log" 2>&1 &
	echo $! >"$ST/master-api.pid"
	for _ in $(seq 1 60); do curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 && break; sleep 1; done
	nohup "$VENV/bin/python" -m raaga_master scheduler >"$ST/logs/scheduler.log" 2>&1 &
	echo $! >"$ST/scheduler.pid"; sleep 3
	nohup "$VENV/bin/python" -m raaga_master outcome-consumer >"$ST/logs/outcome-consumer.log" 2>&1 &
	echo $! >"$ST/outcome-consumer.pid"; sleep 3
	export RAAGA_AGENT_ID=mac-host-agent RAAGA_PROJECT_ID=retail-banking RAAGA_CHILD_AIRFLOW_REF=none \
		RAAGA_TARGET_ENVIRONMENTS=platform-demo RAAGA_STATE_DATABASE="$ST/agent.db" \
		RAAGA_AGENT_LOG_DIRECTORY="$ST/agent-logs" RAAGA_HEARTBEAT_SECONDS=5 RAAGA_MANAGED_RUNTIMES=
	nohup "$VENV/bin/python" -m raaga_agent >"$ST/logs/agent.log" 2>&1 &
	echo $! >"$ST/agent.pid"
)
curl -s http://127.0.0.1:8080/health/ready; echo
echo "master :8080 here, registry in raaga-pg, bus in GKE via :$BUSPORT; agent mac-host-agent (platform-demo); logs in $ST/logs"
