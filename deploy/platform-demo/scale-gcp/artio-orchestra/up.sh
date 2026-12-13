#!/bin/sh
# Artio Orchestra for the GCP scale runs: the master (API, scheduler, outcome consumer)
# and this machine's agent run here, the registry in the local artio-orchestra-pg; the
# bus is the Postgres in the GKE cluster (scale-gcp/gke/bus.yaml), reached
# through a kubectl port-forward — an outbound connection from this machine,
# the only direction it ever connects. The GKE agent reaches the same bus
# inside the cluster.
#
#   scale-gcp/artio-orchestra/up.sh          (re)start everything, the forward first
#   scale-gcp/artio-orchestra/up.sh forward  reopen only the forward (it drops if the pod moves)
#   scale-gcp/artio-orchestra/down.sh
set -eu
H=$(cd "$(dirname "$0")/.." && pwd); DEMO=$(cd "$H/.." && pwd); ARTIO_ORCHESTRA=$(cd "$DEMO/../../../artio-orchestra" && pwd)
VENV=${ARTIO_ORCHESTRA_VENV:-$ARTIO_ORCHESTRA/.venv}
PP="$ARTIO_ORCHESTRA/master/src:$ARTIO_ORCHESTRA/agent/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_core/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_identity/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_kafka/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_calendar/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_secrets/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_storage/src:$ARTIO_ORCHESTRA/tools:$ARTIO_ORCHESTRA"
ST="$H/.state/artio-orchestra"; mkdir -p "$ST/logs" "$ST/agent-logs"
export KUBECONFIG="$H/.state/gke/kubeconfig"
REGISTRY=${ARTIO_ORCHESTRA_REGISTRY_DSN:-postgres://postgres:dev@127.0.0.1:5455/artio-orchestra}
BUSPORT=${ARTIO_ORCHESTRA_BUS_FORWARD_PORT:-5439}

stop() { [ -f "$ST/$1.pid" ] && { kill "$(cat "$ST/$1.pid")" 2>/dev/null || true; }; rm -f "$ST/$1.pid"; }

forward() {
	stop forward-bus
	# A loop, so a forward that drops (the bus pod rescheduled, the API
	# connection reset) is reopened without anyone watching for it.
	( while :; do kubectl -n artio-orchestra port-forward svc/artio-orchestra-bus "$BUSPORT:5432" >>"$ST/logs/forward-bus.log" 2>&1; sleep 2; done ) &
	echo $! >"$ST/forward-bus.pid"
	for _ in $(seq 1 30); do nc -z 127.0.0.1 "$BUSPORT" 2>/dev/null && return 0; sleep 1; done
	echo "bus forward did not open; see $ST/logs/forward-bus.log" >&2; return 1
}

[ "${1:-}" = forward ] && { forward; exit 0; }
[ -x "$VENV/bin/python" ] || { echo "no Artio Orchestra venv at $VENV: python3 -m venv $VENV && $VENV/bin/pip install -e $ARTIO_ORCHESTRA" >&2; exit 2; }
for p in master-api scheduler outcome-consumer agent; do stop "$p"; done
if [ -n "${ARTIO_ORCHESTRA_BUS_DSN:-}" ]; then
	BUS=$ARTIO_ORCHESTRA_BUS_DSN   # a rehearsal against a local bus, no cluster
else
	forward
	PW=$(kubectl -n artio-orchestra get secret artio-orchestra-bus-password -o jsonpath='{.data.password}' | base64 -d)
	BUS="postgres://artio-orchestra:$PW@127.0.0.1:$BUSPORT/artio-orchestra?sslmode=disable&keepalives=1&keepalives_idle=60&keepalives_interval=10&keepalives_count=3"
fi

common() {
	export PYTHONPATH="$PP" ARTIO_ORCHESTRA_TENANT_ID=xogta ARTIO_ORCHESTRA_REPOSITORY_ROOT="$ARTIO_ORCHESTRA" \
		ARTIO_ORCHESTRA_TRANSPORT=postgres ARTIO_ORCHESTRA_BUS_DATABASE="$BUS" ARTIO_ORCHESTRA_BUS_LABEL=PostgreSQL \
		ARTIO_ORCHESTRA_MASTER_STORAGE_BACKEND=postgres ARTIO_ORCHESTRA_REGISTRY_POSTGRES_DSN="$REGISTRY" \
		ARTIO_ORCHESTRA_REGISTRY_DATABASE="$ST/master.db" ARTIO_ORCHESTRA_STATE_DATABASE="$ST/master.db" \
		ARTIO_ORCHESTRA_AUTH_MODE=header ARTIO_ORCHESTRA_JSON_LOGGING=true ARTIO_ORCHESTRA_SCHEDULER_POLL_SECONDS=2
	# Settings (environments, resources) need the administrator role, and in
	# header mode a role header counts only where it is declared trusted. The
	# API binds 127.0.0.1 and has one operator, the person at this machine,
	# which is the condition that declaration stands for.
	export ARTIO_ORCHESTRA_ADMIN_ROLE=admin ARTIO_ORCHESTRA_HEADER_TRUST=true ARTIO_ORCHESTRA_TRUSTED_PROXIES=127.0.0.1/32,::1/128
}
(
	common
	nohup "$VENV/bin/uvicorn" artio_orchestra_master.api:app --no-proxy-headers --host 127.0.0.1 --port 8080 >"$ST/logs/master-api.log" 2>&1 &
	echo $! >"$ST/master-api.pid"
	for _ in $(seq 1 60); do curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 && break; sleep 1; done
	nohup "$VENV/bin/python" -m artio_orchestra_master scheduler >"$ST/logs/scheduler.log" 2>&1 &
	echo $! >"$ST/scheduler.pid"; sleep 3
	nohup "$VENV/bin/python" -m artio_orchestra_master outcome-consumer >"$ST/logs/outcome-consumer.log" 2>&1 &
	echo $! >"$ST/outcome-consumer.pid"; sleep 3
	export ARTIO_ORCHESTRA_AGENT_ID=mac-host-agent ARTIO_ORCHESTRA_PROJECT_ID=retail-banking ARTIO_ORCHESTRA_CHILD_AIRFLOW_REF=none \
		ARTIO_ORCHESTRA_TARGET_ENVIRONMENTS=platform-demo ARTIO_ORCHESTRA_STATE_DATABASE="$ST/agent.db" \
		ARTIO_ORCHESTRA_AGENT_LOG_DIRECTORY="$ST/agent-logs" ARTIO_ORCHESTRA_HEARTBEAT_SECONDS=5 ARTIO_ORCHESTRA_MANAGED_RUNTIMES=
	nohup "$VENV/bin/python" -m artio_orchestra_agent >"$ST/logs/agent.log" 2>&1 &
	echo $! >"$ST/agent.pid"
)
curl -s http://127.0.0.1:8080/health/ready; echo
echo "master :8080 here, registry in artio-orchestra-pg, bus in GKE via :$BUSPORT; agent mac-host-agent (platform-demo); logs in $ST/logs"
