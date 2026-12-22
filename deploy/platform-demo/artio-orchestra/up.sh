#!/bin/sh
# Artio Orchestra on this machine: the Master API, its scheduler and outcome consumer,
# and one Agent, all as host processes over the Postgres bus, so a job's
# command runs here — where artio-run, artio-etl and every service live.
#
#   ./deploy/platform-demo/artio-orchestra/up.sh      (writes pids to .state/artio-orchestra/)
#   ./deploy/platform-demo/artio-orchestra/down.sh
set -eu
cd "$(dirname "$0")"
HERE=$(pwd); DEMO=$(cd .. && pwd); ARTIO_ORCHESTRA=${ARTIO_ORCHESTRA_REPO:-$DEMO/../../../artio-orchestra}
# Artio Orchestra's own environment and source roots (the layout pyproject.toml maps),
# so nothing outside the repository is needed to run it.
VENV=${ARTIO_ORCHESTRA_VENV:-$ARTIO_ORCHESTRA/.venv}
PP=${ARTIO_ORCHESTRA_PYTHONPATH:-$ARTIO_ORCHESTRA/master/src:$ARTIO_ORCHESTRA/agent/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_core/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_identity/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_kafka/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_calendar/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_secrets/src:$ARTIO_ORCHESTRA/libs/artio_orchestra_storage/src:$ARTIO_ORCHESTRA/tools:$ARTIO_ORCHESTRA}
[ -x "$VENV/bin/python" ] || { echo "artio-orchestra/up.sh: $VENV is missing; create it with: python3 -m venv $ARTIO_ORCHESTRA/.venv && $ARTIO_ORCHESTRA/.venv/bin/pip install -e $ARTIO_ORCHESTRA" >&2; exit 2; }
# The master API's port; register.py, console.py and the console read the same variable.
# shellcheck disable=SC2034 # D is read by ports.sh, sourced on this line
D=$DEMO; . "$DEMO/ports.sh"; PORT=$ARTIO_ORCHESTRA_PORT
DSN=${ARTIO_ORCHESTRA_DSN:-postgres://postgres:dev@127.0.0.1:$ARTIO_ORCHESTRA_DB_PORT/artio-orchestra}
ST="$DEMO/.state/artio-orchestra"; mkdir -p "$ST/logs" "$ST/agent-logs"
# The DSN carries the password, so it reaches Orchestra as a file (NAME_FILE),
# owner-only; Orchestra refuses it as a plain variable unless told
# -allow-env-secrets, which the demo does not. One file serves the registry,
# the bus and the agent's journal, which share the database.
DSN_FILE="$ST/postgres-dsn"
( umask 077; printf '%s\n' "$DSN" > "$DSN_FILE.tmp" && mv -f "$DSN_FILE.tmp" "$DSN_FILE" ); chmod 600 "$DSN_FILE"
unset ARTIO_ORCHESTRA_POSTGRES_DSN ARTIO_ORCHESTRA_BUS_DATABASE ARTIO_ORCHESTRA_JOURNAL_DATABASE
common() {
  export PYTHONPATH="$PP" ARTIO_ORCHESTRA_TENANT_ID=xogta ARTIO_ORCHESTRA_REPOSITORY_ROOT="$ARTIO_ORCHESTRA" \
    ARTIO_ORCHESTRA_TRANSPORT=postgres ARTIO_ORCHESTRA_BUS_DATABASE_FILE="$DSN_FILE" ARTIO_ORCHESTRA_BUS_LABEL=PostgreSQL \
    ARTIO_ORCHESTRA_POSTGRES_DSN_FILE="$DSN_FILE" \
    ARTIO_ORCHESTRA_AUTH_MODE=header ARTIO_ORCHESTRA_JSON_LOGGING=true ARTIO_ORCHESTRA_SCHEDULER_POLL_SECONDS=2
  # Settings (environments, resources) need the administrator role, and in
  # header mode a role header counts only where it is declared trusted. The
  # API binds 127.0.0.1 and has one operator, the person at this machine,
  # which is the condition that declaration stands for. Without these two,
  # register.py's first call is refused with 403.
  export ARTIO_ORCHESTRA_ADMIN_ROLE=admin ARTIO_ORCHESTRA_HEADER_TRUST=true ARTIO_ORCHESTRA_TRUSTED_PROXIES=127.0.0.1/32,::1/128
}
# The health checks below cannot tell this master from anything else on its
# port, so a port someone else holds would pass them while the master dies
# on bind. Refuse up front, and name the holder: lsof sees only this user's
# processes, so on macOS netstat (which sees every user's) is asked too.
if ! "$VENV/bin/python" -c 'import socket, sys; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1])))' "$PORT" 2>/dev/null; then
  echo "artio-orchestra/up.sh: port $PORT is already in use. Stop what holds it (artio-orchestra/down.sh, if it is an earlier run of this), or put Artio Orchestra on another port for everything in the demo: export ARTIO_ORCHESTRA_PORT=18080" >&2
  { lsof -nP -iTCP:"$PORT" -sTCP:LISTEN 2>/dev/null || netstat -anv -p tcp 2>/dev/null | awk -v p="[.:]$PORT\$" '$4 ~ p && /LISTEN/ {for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/ && $i !~ /^[0-9.]/) print "  held by " $i " (name:pid)"}'; } >&2 || true
  exit 1
fi
common
# Workload identity for reverse pipelines (ADR 0004): the master signs a
# short-lived token per run (RS256) and the agent hands it to the job as a
# file, ARTIO_REVEAL_TOKEN_FILE. The vaults trust this issuer through its
# JWKS, which estate.sh puts in their reveal policies. Which purpose a job's
# token is pinned to is a profile in identity-profiles.json, chosen by the
# job's runtime_identity_ref (register.py). The signing key is generated
# once, owner-only, and never leaves this directory; the issuer URL is a name
# the vaults match, not an address anything fetches.
ID="$ST/identity"; mkdir -p "$ID/runs"; chmod 700 "$ID" "$ID/runs"
if [ ! -f "$ID/issuer-key.pem" ]; then
  ( umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$ID/issuer-key.pem" 2>/dev/null )
fi
openssl pkey -in "$ID/issuer-key.pem" -pubout -out "$ID/issuer-public.pem" 2>/dev/null
"$VENV/bin/python" -m artio_orchestra_identity.oidc_issuer publish "$ID/published" \
  --issuer https://orchestra.platform-demo.local/identity --public-keys "$ID/issuer-public.pem" >/dev/null
cp "$ID/published/.well-known/jwks.json" "$ID/jwks.json"
cp "$HERE/identity-profiles.json" "$ID/profiles.json"
# The Agent verifies every Orchestra-signed token against the issuer's public
# keys before it reads, delivers or logs a claim (Artio Orchestra v1.6.0), and
# refuses to start with the issuer URL but no keys; the Master publishes the
# same bundle as its JWKS.
export ARTIO_ORCHESTRA_IDENTITY_EXCHANGE_FILE="$ID/profiles.json" \
  ARTIO_ORCHESTRA_IDENTITY_ISSUER_URL=https://orchestra.platform-demo.local/identity \
  ARTIO_ORCHESTRA_IDENTITY_ISSUER_KEY_FILE="$ID/issuer-key.pem" \
  ARTIO_ORCHESTRA_IDENTITY_ISSUER_PUBLIC_KEYS_FILE="$ID/issuer-public.pem"
# nohup: these outlive the terminal that started them. Without it, closing the
# terminal (or, on Windows, the WSL session ending) hangs them up, and the
# next day finds Artio Orchestra gone.
nohup "$VENV/bin/uvicorn" artio_orchestra_master.api:app --no-proxy-headers --host 127.0.0.1 --port "$PORT" > "$ST/logs/master-api.log" 2>&1 < /dev/null & echo $! > "$ST/master-api.pid"
# The API creates the registry and bus tables; the others must not race it
# for CREATE TABLE, so each waits for the one before.
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:$PORT/health/ready >/dev/null 2>&1 && break; sleep 1; done
if ! kill -0 "$(cat "$ST/master-api.pid")" 2>/dev/null || ! curl -sf http://127.0.0.1:$PORT/health/ready >/dev/null 2>&1; then
  echo "artio-orchestra/up.sh: the master API did not become ready; the end of $ST/logs/master-api.log:" >&2
  tail -15 "$ST/logs/master-api.log" >&2
  exit 1
fi
nohup "$VENV/bin/python" -m artio_orchestra_master scheduler > "$ST/logs/scheduler.log" 2>&1 < /dev/null & echo $! > "$ST/scheduler.pid"
sleep 3
nohup "$VENV/bin/python" -m artio_orchestra_master outcome-consumer > "$ST/logs/outcome-consumer.log" 2>&1 < /dev/null & echo $! > "$ST/outcome-consumer.pid"
sleep 3
( export ARTIO_ORCHESTRA_AGENT_ID=mac-host-agent ARTIO_ORCHESTRA_PROJECT_ID=retail-banking ARTIO_ORCHESTRA_CHILD_AIRFLOW_REF=none \
    ARTIO_ORCHESTRA_TARGET_ENVIRONMENTS=platform-demo ARTIO_ORCHESTRA_JOURNAL_DATABASE_FILE="$DSN_FILE" \
    ARTIO_ORCHESTRA_AGENT_LOG_DIRECTORY="$ST/agent-logs" ARTIO_ORCHESTRA_HEARTBEAT_SECONDS=5 ARTIO_ORCHESTRA_MANAGED_RUNTIMES='' \
    ARTIO_ORCHESTRA_IDENTITY_EXCHANGE_ENABLED=true ARTIO_ORCHESTRA_IDENTITY_EXCHANGE_DIRECTORY="$ID/runs"
  nohup "$VENV/bin/python" -m artio_orchestra_agent > "$ST/logs/agent.log" 2>&1 < /dev/null & echo $! > "$ST/agent.pid" )
# An Agent that refuses its settings exits at once; without this the day's
# jobs would wait for it until the run's own timeout.
sleep 3
if ! kill -0 "$(cat "$ST/agent.pid")" 2>/dev/null; then
  echo "artio-orchestra/up.sh: the agent exited at startup; the end of $ST/logs/agent.log:" >&2
  tail -15 "$ST/logs/agent.log" >&2
  exit 1
fi
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:$PORT/health/ready >/dev/null 2>&1 && break; sleep 1; done
curl -s http://127.0.0.1:$PORT/health/ready; echo
echo "master api :$PORT, scheduler, outcome-consumer, agent mac-host-agent (environment platform-demo); logs in $ST/logs"

# Keep the foreground while the processes run, so a supervisor that started
# this script owns their lifetime.
if [ "${ARTIO_ORCHESTRA_UP_WAIT:-0}" = 1 ]; then wait; fi
exit 0

# The mode the estate reads: a local master, to be started again if it stops.
echo local > "$ST/mode"
