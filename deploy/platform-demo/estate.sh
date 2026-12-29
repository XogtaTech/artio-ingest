#!/bin/sh
# The estate as phases: each phase names exactly the services it needs, and
# bringing the estate to a phase starts those and STOPS everything else.
#
#   ./estate.sh 1        the constant plane: Artio Orchestra (API, console), the lake, metrics, lineage, the authoring UI
#   ./estate.sh 2        + Oracle and Artio Keyring      (the customer profile)
#   ./estate.sh 3        + Artio Custody                 (the card feed)
#   ./estate.sh 4        + the branch Postgres     (aggregation, the dimension)
#   ./estate.sh 5        the constant plane without the authoring UI (evidence)
#   ./estate.sh 6        + Artio Custody, Artio Keyring and the settlement Postgres (reverse pipelines)
#   ./estate.sh 0        nothing at all
#   ./estate.sh status   what is up, and what it costs
#
# Stopping is the point. The whole estate is 14 GB in the Docker VM and the
# two heavy host processes (artio-extract on the profile, artio-etl on the
# feed) are 3 GB each; no phase needs more than 7 GB of it. A service that
# the next step does not use is stopped, not left running, and its data
# stays in its volume for the next time it is needed. Artio Orchestra runs this
# script itself between jobs (see artio-orchestra/register.py), so the DAG carries the
# lifecycle rather than a person remembering it.
#
# Stopped means `docker stop`: memory freed, data kept. `./estate.sh purge`
# is the only thing here that deletes.
set -eu
D=$(cd "$(dirname "$0")" && pwd)
X=$(cd "$D/../../.." && pwd)                       # XogtaTech
ARTIO="$X/artio-ingest"; KEYRING="$X/artio-keyring"; CUSTODY="$X/artio-custody"
COMPOSE_SRC="$ARTIO/deploy/blogstack/docker-compose.yml"
COMPOSE_OBS="$ARTIO/deploy/observability/docker-compose.yml"
# The Compose plugin is not installed on this machine; the standalone binary is.
if docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"; else COMPOSE="docker-compose"; fi
ST="$D/.state"; mkdir -p "$ST"; chmod 700 "$ST"
. "$D/ports.sh"   # every host port, chosen by setup.sh and kept in .state/ports.env
KEYRING_MEM=${KEYRING_MEM:-6g}
# The bank's core database (env.sh): phase 2 starts it beside Artio Keyring.
CORE_DB=${ARTIO_CORE_DB:-$(cat "$ST/core-db" 2>/dev/null || echo oracle)}
case $CORE_DB in postgres) CORE_SVC=src-pg ;; *) CORE_SVC=oracle ;; esac

# What each phase needs. Everything not named is stopped.
phase_services() {
  case "$1" in
    0) echo "" ;;
    1) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring" ;;
    2) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring $CORE_SVC keyring" ;;
    3) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring custody" ;;
    4) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring src-pg kafka keyring" ;;
    5) echo "artio-orchestra-db lake obs lineage artio-orchestra vault" ;;
    6) echo "artio-orchestra-db lake obs lineage artio-orchestra vault custody keyring settlement" ;;
    *) echo "estate.sh: no phase $1" >&2; exit 2 ;;
  esac
}
ALL="artio-orchestra-db lake obs lineage artio-orchestra vault authoring oracle keyring custody settlement src-pg kafka mysql mariadb mssql db2 sybase hana mongodb"
has() { case " $1 " in *" $2 "*) return 0;; esac; return 1; }
say() { printf '\033[1m%s\033[0m\n' "$*"; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
exists()  { docker inspect "$1" >/dev/null 2>&1; }
start_if() { for c in "$@"; do if exists "$c" && ! running "$c"; then docker start "$c" >/dev/null; fi; done; return 0; }
stop_if()  { for c in "$@"; do running "$c" && docker stop "$c" >/dev/null && echo "  stopped $c"; done; return 0; }
# The host ports each service publishes, and a container that holds them
# when the service is up. A port someone else holds is the failure that does
# not announce itself: Colima's forwarder cannot bind it, docker reports the
# container up, and the demo's clients reach the other program or nothing.
service_ports() {
  case "$1" in
    artio-orchestra-db) echo "artio-orchestra-pg $ARTIO_ORCHESTRA_DB_PORT" ;;
    lake)       echo "artio-minio $ARTIO_LAKE_PORT $ARTIO_CATALOG_PORT $ARTIO_CATALOG_B_PORT" ;;
    obs)        echo "observability-grafana-1 $ARTIO_GRAFANA_PORT $ARTIO_TEMPO_PORT $ARTIO_OTLP_GRPC_PORT $ARTIO_OTLP_HTTP_PORT $ARTIO_OTEL_METRICS_PORT $ARTIO_PROMETHEUS_PORT $ARTIO_PUSHGATEWAY_PORT" ;;
    lineage)    echo "artio-marquez-api $ARTIO_MARQUEZ_WEB_PORT $ARTIO_MARQUEZ_API_PORT $ARTIO_MARQUEZ_ADMIN_PORT" ;;
    vault)      echo "artio-vault $ARTIO_VAULT_PORT" ;;
    oracle)     echo "artio-src-oracle $ARTIO_ORACLE_PORT" ;;
    keyring)    echo "artio-keyringd $ARTIO_KEYRING_PG_PORT $ARTIO_KEYRING_PG_STANDBY_PORT $ARTIO_KEYRING_PORT $ARTIO_KEYRING_ADMIN_PORT" ;;
    custody)    echo "tok-gateway $ARTIO_CUSTODY_BATCH_PORT $ARTIO_CUSTODY_VAULT_PORT $ARTIO_CUSTODY_GATEWAY_PORT $ARTIO_CUSTODY_ADMIN_PORT" ;;
    src-pg)     echo "artio-src-pg $ARTIO_SRC_PG_PORT" ;;
    settlement) echo "artio-settlement-pg $ARTIO_SETTLEMENT_PG_PORT" ;;
    kafka)      echo "artio-src-kafka $ARTIO_KAFKA_PORT" ;;
    mysql)      echo "artio-src-mysql $ARTIO_MYSQL_PORT" ;;
    mariadb)    echo "artio-src-mariadb $ARTIO_MARIADB_PORT" ;;
    mssql)      echo "artio-src-mssql $ARTIO_MSSQL_PORT" ;;
    db2)        echo "artio-src-db2 $ARTIO_DB2_PORT" ;;
    sybase)     echo "artio-src-sybase $ARTIO_SYBASE_PORT" ;;
    hana)       echo "artio-src-hana $ARTIO_HANA_PORT" ;;
    mongodb)    echo "artio-src-mongodb $ARTIO_MONGODB_PORT" ;;
  esac
}
port_free() { python3 -c 'import socket, sys; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1])))' "$1" 2>/dev/null; }
port_holder() {
  { lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 {print $1 ":" $2; exit}'; } | grep . ||
    netstat -anv -p tcp 2>/dev/null | awk -v p="[.:]$1\$" '$4 ~ p && /LISTEN/ {for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/ && $i !~ /^[0-9.]/) {print $i; exit}}'
}
# The EHR engines publish 55541-55548 (unless ports.sh moved them), inside Linux's ephemeral range
# (32768-60999). In the Docker VM every connection forwarded from this Mac to
# a published port is a loopback connection from a random port of that range,
# so under load one now and then sat on 55544 the moment Oracle started:
# "failed to bind host port 127.0.0.1:55544: address already in use", and the
# failed start left the container without its network, so every later start
# died with ORA-00600 [ksipc: no private ips avail]. Reserving the ports keeps
# the kernel from handing them out. The VM forgets on restart, so every run
# sets it; a privileged container on the VM's network reaches its sysctl on
# Colima and Docker Desktop alike.
RESERVED_PORTS="$ARTIO_MYSQL_PORT,$ARTIO_MARIADB_PORT,$ARTIO_MSSQL_PORT,$ARTIO_ORACLE_PORT,$ARTIO_DB2_PORT,$ARTIO_SYBASE_PORT,$ARTIO_HANA_PORT,$ARTIO_MONGODB_PORT"
reserve_ports() {
  docker run --rm --privileged --net=host --user 0 --entrypoint sh curlimages/curl:8.10.1 -c '
    f=/proc/sys/net/ipv4/ip_local_reserved_ports; cur=$(cat $f); add=""
    for p in $(echo "$1" | tr , " "); do
      in=0; for r in $(echo "$cur" | tr , " "); do
        case $r in *-*) [ "$p" -ge "${r%-*}" ] && [ "$p" -le "${r#*-}" ] && in=1 ;; *) [ "$p" = "$r" ] && in=1 ;; esac
      done
      [ $in = 1 ] || add="${add:+$add,}$p"
    done
    [ -z "$add" ] || echo "${cur:+$cur,}$add" > $f' sh "$RESERVED_PORTS" >/dev/null 2>&1 ||
    echo "  warning: could not reserve ports $RESERVED_PORTS in the Docker VM; an engine may fail to start under load" >&2
}
# A port one of the demo's own running containers publishes is the demo's,
# whatever holds it on the host (docker-proxy, or Colima's and Docker
# Desktop's forwarders): a service of several containers (Artio Keyring is the
# daemon and two Postgres) is restarted one container at a time.
ours() {  # <host port>
  docker ps --format '{{.Names}} {{.Ports}}' | grep -E '^(artio-|tok-|observability-)' | grep -q -E "[:]$1->"
}
check_ports() {  # <service>: refuse to start it on ports another program holds
  # shellcheck disable=SC2046 # the split is intended: service_ports prints one word per port
  set -- $(service_ports "$1") ; [ $# -gt 0 ] || return 0
  owner=$1; shift
  running "$owner" && return 0
  for port in "$@"; do
    if ! port_free "$port" && ! ours "$port"; then
      echo "estate.sh: port $port is held by $(port_holder "$port" || echo 'another program'), and the demo recorded it for $1 in .state/ports.env. Something took it since setup.sh chose it: stop that program, or move the demo off it with ./estate.sh 0 && ./setup.sh --reassign-ports." >&2
      exit 1
    fi
  done
}
# Artio Custody's test environment names its host ports GATEWAY_PORT,
# VAULT_PORT and ADMIN_PORT; the demo's are the ones ports.sh recorded.
custody_ports() { GATEWAY_PORT=$ARTIO_CUSTODY_GATEWAY_PORT VAULT_PORT=$ARTIO_CUSTODY_VAULT_PORT ADMIN_PORT=$ARTIO_CUSTODY_ADMIN_PORT "$@"; }
# A container keeps the host port it was created with. When ports.sh has
# recorded another since (setup.sh --reassign-ports), the container is made
# again on the new one rather than started on the old: its data is in named
# volumes or under .state, which stay. Prints nothing when they agree.
published() {  # <container> <container port>: the host port it was created with
  docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{$p}}={{(index $b 0).HostPort}} {{end}}' "$1" 2>/dev/null |
    tr ' ' '\n' | sed -n "s#^$2/tcp=##p"
}
republish() {  # <container> <container port> <recorded host port> [<container port> <host port>]...
  c=$1; shift
  exists "$c" || return 0
  while [ $# -ge 2 ]; do
    have=$(published "$c" "$1")
    if [ -n "$have" ] && [ "$have" != "$2" ]; then
      echo "  $c was published on $have and the recorded port is now $2; making it again" >&2
      docker rm -f "$c" >/dev/null; return 0
    fi
    shift 2
  done
}
# Artio Custody's and Artio Keyring's test environments hold state that is not
# made again by starting them, so a moved port there is a purge.
stale_testenv() {  # <container> <container port> <recorded host port>
  have=$(published "$1" "$2")
  if [ -n "$have" ] && [ "$have" != "$3" ]; then
    echo "estate.sh: $1 is published on $have but the recorded port is now $3; its test environment cannot be moved in place. ./estate.sh purge, then ./estate.sh again." >&2
    exit 1
  fi
}
# The consoles are Vite dev servers run through npm, and npm passes a hangup on
# to the server whatever nohup said: closing the terminal, or on Windows the
# WSL session ending, took all three down. A session of their own (setsid,
# where there is one; macOS has none) never receives that hangup.
if command -v setsid >/dev/null 2>&1; then DETACH=setsid; else DETACH='nohup'; fi
# Where the five things a person opens listen: the three consoles, Grafana
# and Marquez's web UI. This machine's loopback; the demo image sets 0.0.0.0
# inside its container, which publishes them on the host's loopback only.
PUBLIC_BIND=${ARTIO_PUBLIC_BIND:-127.0.0.1}; export ARTIO_PUBLIC_BIND=$PUBLIC_BIND
wait_http() { for _ in $(seq 1 "${3:-60}"); do curl -sf "$1" >/dev/null 2>&1 && return 0; sleep 2; done; echo "  $2 not ready" >&2; return 1; }

# ---------------------------------------------------------------- artio-orchestra-db --
# Artio Orchestra's bus and registry. Its own Postgres, so no other service's database
# doubles as Artio Orchestra's and stopping that service cannot take Artio Orchestra down.
up_artio_orchestra_db() {
  republish artio-orchestra-pg 5432 "$ARTIO_ORCHESTRA_DB_PORT"
  if ! exists artio-orchestra-pg; then
    docker run -d --name artio-orchestra-pg -p "127.0.0.1:$ARTIO_ORCHESTRA_DB_PORT:5432" -v artio-orchestra-pg:/var/lib/postgresql/data -e POSTGRES_PASSWORD=dev -e POSTGRES_DB=artio-orchestra postgres:17-alpine >/dev/null
  else start_if artio-orchestra-pg; fi
  for _ in $(seq 1 30); do docker exec artio-orchestra-pg pg_isready -h 127.0.0.1 -U postgres -q 2>/dev/null && break; sleep 1; done
}
down_artio_orchestra_db() { stop_if artio-orchestra-pg; }

# -------------------------------------------------------------------- lake --
# The sources compose file joins an external network so benchmarks elsewhere
# can reach the same containers; it has to exist before compose will start.
up_lake() {
  docker network inspect artiobench >/dev/null 2>&1 || docker network create artiobench >/dev/null
  $COMPOSE -f "$COMPOSE_SRC" up -d minio minio-init iceberg-rest iceberg-rest-b 2>&1 | grep -iv "^\s*$\|running\|created\|started\|pulled" || true
  wait_http "http://localhost:$ARTIO_CATALOG_PORT/v1/config" lake
  # The second catalog over the second bucket: the local stand-in for a
  # second cloud, so a load committed into two catalogs is proven here first.
  wait_http "http://localhost:$ARTIO_CATALOG_B_PORT/v1/config" lake-b
}
down_lake() { stop_if artio-iceberg-rest-b artio-iceberg-rest artio-minio; }

# --------------------------------------------------------------------- obs --
# Prometheus scrapes two services on the host (Custody's gateway metrics and
# the ETL control plane); its file is rendered with the ports they are on.
up_obs() {
  export ARTIO_PROMETHEUS_CONFIG="$ST/prometheus.yml"
  sed -e "s/host.docker.internal:19464/host.docker.internal:$ARTIO_CUSTODY_ADMIN_PORT/" \
      -e "s/host.docker.internal:8000/host.docker.internal:$ARTIO_ETL_API_PORT/" \
      "$ARTIO/deploy/observability/prometheus/prometheus.yml" > "$ARTIO_PROMETHEUS_CONFIG"
  $COMPOSE -f "$COMPOSE_OBS" up -d >/dev/null 2>&1; wait_http "http://127.0.0.1:$ARTIO_PUSHGATEWAY_PORT/-/ready" pushgateway
}
down_obs() { stop_if observability-grafana-1 observability-prometheus-1 observability-pushgateway-1 observability-tempo-1 observability-otel-collector-1; }

# ----------------------------------------------------------------- lineage --
# Marquez, the OpenLineage collector every artio-run reports to; its web UI
# on ARTIO_MARQUEZ_WEB_PORT (3001) because Grafana holds 3000. marquez.sh makes
# images of its own where Docker is not x86-64, as Marquez publishes no others.
up_lineage() {
  republish artio-marquez-api 5000 "$ARTIO_MARQUEZ_API_PORT" 5001 "$ARTIO_MARQUEZ_ADMIN_PORT"
  republish artio-marquez-web 3000 "$ARTIO_MARQUEZ_WEB_PORT"
  exists artio-marquez-web || docker rm -f artio-marquez-api >/dev/null 2>&1 || true   # marquez.sh up makes all three
  if ! exists artio-marquez-api; then (cd "$ARTIO" && MARQUEZ_WEB_PORT=$ARTIO_MARQUEZ_WEB_PORT MARQUEZ_API_PORT=$ARTIO_MARQUEZ_API_PORT \
      MARQUEZ_ADMIN_PORT=$ARTIO_MARQUEZ_ADMIN_PORT MARQUEZ_WEB_BIND=$PUBLIC_BIND bash deploy/marquez/marquez.sh up >/dev/null)
  else start_if artio-marquez-db artio-marquez-api artio-marquez-web; fi
  wait_http "http://localhost:$ARTIO_MARQUEZ_ADMIN_PORT/healthcheck" marquez 90 || true
}
down_lineage() { stop_if artio-marquez-web artio-marquez-api artio-marquez-db; }

# --------------------------------------------------------------- authoring --
# artio's authoring plane on the host: the API (the classifier and artio-run
# validate live behind it) and the UI, on the ports ports.sh recorded.
up_authoring() {
  mkdir -p "$ST/authoring"
  if ! curl -sf "http://127.0.0.1:$ARTIO_INGEST_API_PORT/v1/health" >/dev/null 2>&1 && ! curl -sf "http://127.0.0.1:$ARTIO_INGEST_API_PORT/docs" >/dev/null 2>&1; then
    ( . "$D/env.sh"; cd "$ARTIO/artio-ingest-api"; export PATH="$HOME/.artio/bin:$PATH"
      # Where an onboarding hands its confirmed pipelines: this machine's
      # Orchestra, its agent, the demo's runner, and a directory of its own.
      export ARTIO_ORCHESTRA_URL="http://127.0.0.1:$ARTIO_ORCHESTRA_PORT" ARTIO_ORCHESTRA_PROJECT=retail-banking \
        ARTIO_ORCHESTRA_TENANT=xogta ARTIO_ORCHESTRA_ENVIRONMENT=platform-demo \
        ARTIO_ORCHESTRA_RUNNER="$D/artio-orchestra/run-job.sh ingest" ARTIO_PIPELINES_DIR="$ST/pipelines" \
        ARTIO_BIN="$HOME/.artio/bin" \
        ARTIO_API_ORIGINS="http://localhost:$ARTIO_INGEST_UI_PORT,http://127.0.0.1:$ARTIO_INGEST_UI_PORT,http://localhost:$ARTIO_ORCHESTRA_UI_PORT,http://127.0.0.1:$ARTIO_ORCHESTRA_UI_PORT"
      exec nohup .venv/bin/uvicorn --app-dir src artio_ingest_api.app:app --host 127.0.0.1 --port "$ARTIO_INGEST_API_PORT" > "$ST/authoring/api.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/api.pid"
  fi
  if ! curl -sf "http://127.0.0.1:$ARTIO_INGEST_UI_PORT/" >/dev/null 2>&1; then
    ( cd "$ARTIO/artio-ingest-ui"; export VITE_ETL_URL="http://localhost:$ARTIO_ETL_UI_PORT" ARTIO_INGEST_API="http://127.0.0.1:$ARTIO_INGEST_API_PORT"
      exec $DETACH npm run dev -- --host "$PUBLIC_BIND" --port "$ARTIO_INGEST_UI_PORT" > "$ST/authoring/ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/ui.pid"
  fi
  # artio-etl's editor and its control plane: the pipelines in etl/, every
  # save judged by artio-etl. Part of the authoring plane since the day the
  # editor's picker came up empty because the control plane was not running.
  if ! curl -sf "http://127.0.0.1:$ARTIO_ETL_API_PORT/v1/pipelines" >/dev/null 2>&1; then
    ( cd "$D"; exec nohup python3 "$X/artio-etl/services/api/control_plane.py" --pipelines etl --connections etl/connections.json --manifests evidence/etl --port "$ARTIO_ETL_API_PORT" > "$ST/authoring/control-plane.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/control-plane.pid"
  fi
  if ! curl -sf "http://127.0.0.1:$ARTIO_ETL_UI_PORT/" >/dev/null 2>&1; then
    ( cd "$X/artio-etl/ui"; export ARTIO_ETL_API="http://127.0.0.1:$ARTIO_ETL_API_PORT"
      exec $DETACH npm run dev -- --host "$PUBLIC_BIND" --port "$ARTIO_ETL_UI_PORT" > "$ST/authoring/etl-ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/etl-ui.pid"
  fi
  wait_http "http://127.0.0.1:$ARTIO_INGEST_UI_PORT/" artio-ingest-ui 30 && wait_http "http://127.0.0.1:$ARTIO_INGEST_API_PORT/docs" artio-ingest-api 90
  # The lake needs no registering: the API lists the catalogs file env.sh
  # chose (ARTIO_CATALOGS_FILE), so the authoring pages offer bank-lake and a
  # contract written there names it.
}
down_authoring() {
  for p in api ui control-plane etl-ui; do
    if [ -f "$ST/authoring/$p.pid" ]; then kill "$(cat "$ST/authoring/$p.pid")" 2>/dev/null && echo "  stopped $p"; rm -f "$ST/authoring/$p.pid"; fi
  done
  pkill -f "artio_ingest_api.app:app" 2>/dev/null || true
  pkill -f "artio-ingest-ui/node_modules/.bin/vite" 2>/dev/null || true
  pkill -f "artio-etl/ui/node_modules/.bin/vite" 2>/dev/null || true
  pkill -f "artio-etl/services/api/control_plane.py" 2>/dev/null || true
}

# ------------------------------------------------------------------- vault --
# The estate's HashiCorp Vault: every credential the runs read, by reference.
up_vault()   { republish artio-vault 8200 "$ARTIO_VAULT_PORT"; VAULT_PORT=$ARTIO_VAULT_PORT "$D/vault/up.sh" >/dev/null && echo "  vault up"; }
down_vault() { "$D/vault/down.sh"; }

# ------------------------------------------------------------------- artio-orchestra --
# Host processes. Artio Orchestra is in every phase but 0, and this script is what
# Artio Orchestra runs between jobs, so it must never stop Artio Orchestra from inside a job:
# down_artio_orchestra is reached only from `estate.sh 0` at a shell.
up_artio_orchestra() {
  # When the master runs in a cloud (artio-orchestra/up-cloud.sh), a dead health check
  # means the tunnel to it dropped, not that the master is gone: the tunnel
  # is opened again. Starting the local master beside the cloud one gave
  # the estate two schedulers for a quarter of an hour (README finding 70).
  if [ -f "$ST/artio-orchestra/mode" ] && [ "$(cat "$ST/artio-orchestra/mode")" = cloud ]; then
    curl -sf http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/health/ready >/dev/null 2>&1 || "$D/artio-orchestra/forward-cloud.sh" >/dev/null
    return 0
  fi
  curl -sf http://127.0.0.1:$ARTIO_ORCHESTRA_PORT/health/ready >/dev/null 2>&1 || "$D/artio-orchestra/up.sh" >/dev/null
  # The console: Artio Orchestra's own UI, proxying /api to the Master.
  if ! curl -sf "http://127.0.0.1:$ARTIO_ORCHESTRA_UI_PORT/" >/dev/null 2>&1; then
    mkdir -p "$ST/artio-orchestra"
    mkdir -p "$ST/artio-orchestra/logs"
    ( cd "$X/artio-orchestra/ui"; export ARTIO_ORCHESTRA_API="http://127.0.0.1:$ARTIO_ORCHESTRA_PORT" VITE_ARTIO_ORCHESTRA_PROJECT=retail-banking; exec $DETACH npm run dev -- --config "$D/artio-orchestra/console.vite.mjs" --host "$PUBLIC_BIND" --port "$ARTIO_ORCHESTRA_UI_PORT" > "$ST/artio-orchestra/logs/console.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/artio-orchestra/console.pid"
    wait_http "http://127.0.0.1:$ARTIO_ORCHESTRA_UI_PORT/" artio-orchestra-console 30 || true
  fi
}
down_artio_orchestra() {
  "$D/artio-orchestra/down.sh" >/dev/null 2>&1 || true
  # A console that already died leaves its pid behind: the kill then fails,
  # and as the last of an && list that would end the script under set -e.
  [ -f "$ST/artio-orchestra/console.pid" ] && { kill "$(cat "$ST/artio-orchestra/console.pid")" 2>/dev/null || true; }; rm -f "$ST/artio-orchestra/console.pid"
  pkill -f "artio-orchestra/ui/node_modules/.bin/vite" 2>/dev/null || true
  echo "  stopped artio-orchestra"
}

# ------------------------------------------------------------------ oracle --
up_oracle() {
  $COMPOSE -f "$COMPOSE_SRC" up -d source-oracle >/dev/null 2>&1
  # The answer is a line that is exactly 1. "grep 1" also matched the error
  # a listener gives before the database registers (ORA-12514), and called
  # Oracle ready while FREEPDB1 was still refusing connections.
  for _ in $(seq 1 90); do docker exec artio-src-oracle sh -c 'echo "select 1 from dual;" | sqlplus -s system/artio@localhost/FREEPDB1' 2>/dev/null | grep -qx '[[:space:]]*1' && return 0; sleep 2; done
  echo "  oracle not ready" >&2; return 1
}
down_oracle() { stop_if artio-src-oracle; }

# ------------------------------------------------------------------ src-pg --
up_src_pg()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-pg >/dev/null 2>&1; for _ in $(seq 1 30); do docker exec artio-src-pg pg_isready -h 127.0.0.1 -U artio -d sourcedb -q 2>/dev/null && return 0; sleep 1; done; return 1; }
down_src_pg() { stop_if artio-src-pg; }

# ------------------------------------------------------------------- kafka --
# The stream source: one broker, its topics kept across phases on the
# container's own disk, so what a producer wrote yesterday is still there for
# the window that reads it today.
up_kafka()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-kafka >/dev/null 2>&1; for _ in $(seq 1 60); do docker exec artio-src-kafka /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092 >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
down_kafka() { stop_if artio-src-kafka; }

# ------------------------------------------------- the EHR engines (ehr/) --
# Started by ehr/ehr.sh for the source kinds a tester picks, one heavy engine
# at a time; no phase names them, so every phase stops them again.
health_of() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null; }
up_mysql()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-mysql >/dev/null 2>&1;   for _ in $(seq 1 90); do [ "$(health_of artio-src-mysql)" = healthy ] && return 0; sleep 2; done; echo "  mysql not ready" >&2; return 1; }
up_mariadb() { $COMPOSE -f "$COMPOSE_SRC" up -d source-mariadb >/dev/null 2>&1; for _ in $(seq 1 90); do [ "$(health_of artio-src-mariadb)" = healthy ] && return 0; sleep 2; done; echo "  mariadb not ready" >&2; return 1; }
up_mssql() {
  $COMPOSE -f "$COMPOSE_SRC" up -d source-mssql >/dev/null 2>&1
  # Ready is the recovery line of this start: every start logs one, so on a
  # restart the whole log matched at once and the load met a server still
  # coming up. The image has no sqlcmd to ask it instead.
  started=$(docker inspect -f '{{.State.StartedAt}}' artio-src-mssql)
  for _ in $(seq 1 90); do docker logs --since "$started" artio-src-mssql 2>&1 | grep -q 'Recovery is complete' && return 0; sleep 2; done
  echo "  mssql not ready" >&2; return 1
}
up_db2() {
  # amd64 only, so emulated on Apple silicon: the first start creates the
  # instance and the emr database, which takes several minutes there.
  $COMPOSE -f "$COMPOSE_SRC" up -d source-db2 >/dev/null 2>&1
  # db2profile is sourced, not left to the login shell: under Rosetta (Colima
  # on Apple silicon) argv[0] is not preserved, bash does not know it is a
  # login shell, and db2 was "not found" while the database was up.
  # Ready is the database taking a connection. The setup line in the log is
  # there from the first start onwards, so on a restart it matched at once,
  # while the instance was still coming up and refused every statement.
  for _ in $(seq 1 300); do
    docker exec artio-src-db2 su - db2inst1 -c '. ~/sqllib/db2profile; db2 connect to emr' >/dev/null 2>&1 && return 0; sleep 3
  done
  echo "  db2 not ready" >&2; return 1
}
down_mysql()   { stop_if artio-src-mysql; }
down_mariadb() { stop_if artio-src-mariadb; }
down_mssql()   { stop_if artio-src-mssql; }
down_db2()     { stop_if artio-src-db2; }
up_sybase() {
  $COMPOSE -f "$COMPOSE_SRC" up -d source-sybase >/dev/null 2>&1
  # Ready is its entrypoint done (it makes testdb and a login after the
  # server is up, on every start) and the server answering. This start's
  # log only: the line is there from every earlier start too.
  started=$(docker inspect -f '{{.State.StartedAt}}' artio-src-sybase)
  for _ in $(seq 1 200); do
    docker logs --since "$started" artio-src-sybase 2>&1 | grep -q 'SYBASE INITIALIZED' &&
      docker exec artio-src-sybase bash -c '. /opt/sybase/SYBASE.sh; printf "select 1\ngo\n" | isql -Usa -PmyPassword -SMYSYBASE -b' 2>/dev/null | grep -qx '[[:space:]]*1[[:space:]]*' && return 0
    sleep 3
  done
  echo "  sybase not ready" >&2; return 1
}
# SAP HANA, express edition: about 8 GB of memory, so it runs only with the
# other heavy engines stopped (ehr/ehr.sh and ehr/onboard.sh take one engine
# at a time). Its data and its password file are in .state/hana: the
# password, generated once into .state/hana.env (env.sh does the same), is
# written as the file the container reads at start; HANA deletes it once
# read, so it is written again every time.
up_hana() {
  # SAP ships HANA express for x86_64 Linux only. On Apple silicon it does not
  # come up: under QEMU it has no asynchronous I/O (io_setup), and under
  # Rosetta the system database starts but the tenant never does, with no
  # trace saying why (tried 2026-12-06). Said here rather than after ten
  # minutes of starting; ARTIO_HANA_ON_ARM=1 tries anyway.
  if [ "$(docker info --format '{{.Architecture}}' 2>/dev/null)" = aarch64 ] && [ "${ARTIO_HANA_ON_ARM:-0}" != 1 ]; then
    echo "  hana: SAP HANA express runs on x86_64 Linux only, not on this Apple-silicon Docker (ARTIO_HANA_ON_ARM=1 to try anyway)" >&2
    return 1
  fi
  if [ ! -f "$ST/hana.env" ]; then
    (umask 077; echo "ARTIO_HANA_PASSWORD=Hx$(openssl rand -hex 12)7" > "$ST/hana.env")
  fi
  pw=$(sed -n 's/^ARTIO_HANA_PASSWORD=//p' "$ST/hana.env")
  M="$ST/hana"; mkdir -p "$M"
  (umask 077; printf '{"master_password":"%s"}\n' "$pw" > "$M/password.json")
  # HANA runs as hxeadm (12000:79) and writes its volumes here. Where this
  # user cannot hand the directory over (a Mac without sudo), it is opened
  # instead; .state above it is this user's alone either way.
  if ! chown -R 12000:79 "$M" 2>/dev/null; then chmod 777 "$M"; chmod 644 "$M/password.json"; fi
  ARTIO_HANA_MOUNTS="$M" $COMPOSE -f "$COMPOSE_SRC" up -d source-hana >/dev/null 2>&1
  # Every statement goes through the key ARTIO in hxeadm's secure store, so
  # no password is on this host's command lines or in a loader's script; it
  # reaches the container on stdin.
  for _ in $(seq 1 60); do
    printf '%s\n' "$pw" | docker exec -i artio-src-hana bash -c 'read -r pw; /usr/sap/HXE/HDB90/exe/hdbuserstore SET ARTIO localhost:39041 SYSTEM "$pw"' >/dev/null 2>&1 && break
    sleep 2
  done
  # The first start sets the instance up, which takes several minutes;
  # ready is the tenant database answering a query.
  for _ in $(seq 1 600); do
    docker exec artio-src-hana /usr/sap/HXE/HDB90/exe/hdbsql -U ARTIO -a -x "SELECT 1 FROM DUMMY" 2>/dev/null | grep -qx '[[:space:]]*1[[:space:]]*' && return 0
    if ! running artio-src-hana; then
      # HANA writes through Linux's asynchronous I/O. An amd64 image emulated
      # by QEMU (Colima on Apple silicon without Rosetta) has no such system
      # call, and HANA stops with a stack trace that does not say so.
      if docker logs artio-src-hana 2>&1 | grep -q "Error calling io_setup"; then
        echo "  hana stopped: its emulation has no asynchronous I/O (io_setup); on Apple silicon start Colima with Rosetta: colima stop && colima start --vm-type vz --vz-rosetta" >&2
      else
        echo "  hana stopped while starting: docker logs artio-src-hana" >&2
      fi
      return 1
    fi
    sleep 3
  done
  echo "  hana not ready" >&2; return 1
}
# MongoDB, read through its out-of-process connector. The root password is
# generated once into .state/mongodb.env (env.sh does the same) and reaches
# the container as its environment; the image makes the root user only on an
# empty data directory, so the volume is kept only while it was made with
# this password. A digest of it, not the password, is kept beside it to say
# so: a new password (a purged .state) starts the database again, which the
# next data step reloads.
up_mongodb() {
  if [ ! -f "$ST/mongodb.env" ]; then
    (umask 077; echo "ARTIO_MONGODB_PASSWORD=Mx$(openssl rand -hex 12)7" > "$ST/mongodb.env")
  fi
  ARTIO_MONGODB_PASSWORD=$(sed -n 's/^ARTIO_MONGODB_PASSWORD=//p' "$ST/mongodb.env"); export ARTIO_MONGODB_PASSWORD
  made=$(printf '%s' "$ARTIO_MONGODB_PASSWORD" | openssl dgst -sha256 | sed 's/^.* //')
  if [ "$(cat "$ST/mongodb.volume" 2>/dev/null)" != "$made" ]; then
    docker rm -f -v artio-src-mongodb >/dev/null 2>&1 || true
    docker volume rm -f artio-src-mongodb-data >/dev/null 2>&1 || true
    (umask 077; echo "$made" > "$ST/mongodb.volume")
  fi
  $COMPOSE -f "$COMPOSE_SRC" up -d source-mongodb >/dev/null 2>&1
  # Ready is the root user signing in, which on a first start is after the
  # entrypoint has made it. The password is read inside the container from
  # its own environment, so it is on no command line, here or there.
  for _ in $(seq 1 90); do
    docker exec artio-src-mongodb mongosh --quiet --norc --eval \
      'db.getSiblingDB("admin").auth("root", process.env.MONGO_INITDB_ROOT_PASSWORD).ok && db.getSiblingDB("admin").runCommand({ping: 1}).ok' \
      2>/dev/null | grep -qx '1' && return 0
    sleep 2
  done
  echo "  mongodb not ready" >&2; return 1
}
down_sybase() { stop_if artio-src-sybase; }
down_hana()   { stop_if artio-src-hana; }
down_mongodb() { stop_if artio-src-mongodb; }

# ----------------------------------------------------------------- keyring --
# The replicated pair from keyring's own test environment, and artio-keyringd on
# top of it with a cgroup cap: the heap policy holds it under 3 GB, so a cap
# at 6 GB turns any regression into a fast kill rather than a slow squeeze.
# Its KEKs are generated once into .state/keyring.env (mode 600) and never
# printed; the restricted capability lives only in that file.
up_keyring() {
  stale_testenv artio-keyring-pg-primary 5432 "$ARTIO_KEYRING_PG_PORT"
  stale_testenv artio-keyring-pg-standby 5432 "$ARTIO_KEYRING_PG_STANDBY_PORT"
  republish artio-keyringd 18090 "$ARTIO_KEYRING_PORT" 18091 "$ARTIO_KEYRING_ADMIN_PORT"
  if ! exists artio-keyring-pg-primary; then
    (cd "$KEYRING" && PORT=$ARTIO_KEYRING_PG_PORT PORT_STANDBY=$ARTIO_KEYRING_PG_STANDBY_PORT sh deploy/testenv/up.sh >/dev/null)
    # A new database: an index or daemon from the last one would refuse it
    # ("built from a different database"), so they start over with it.
    docker rm -f artio-keyringd >/dev/null 2>&1 || true
    docker volume rm artio-keyring-index >/dev/null 2>&1 || true
  else start_if artio-keyring-pg-primary artio-keyring-pg-standby; fi
  if [ ! -f "$ST/keyring.env" ]; then
    # In a subshell: a bare umask would make every later file private too,
    # and containers that run as their own user could not read them.
    (umask 077
    {
      echo "ARTIO_KEYRING_DSN=postgres://postgres:dev@artio-keyring-pg-primary:5432/artio_keyring?sslmode=disable"
      echo "ARTIO_KEYRING_KEK=$(openssl rand -hex 32)"
      echo "ARTIO_KEYRING_KEK_RESTRICTED=$(openssl rand -hex 32)"
      echo "ARTIO_KEYRING_RESTRICTED_CAPABILITY=$(openssl rand -hex 24)"
    } > "$ST/keyring.env")
  fi
  # An env file from before the rename names the old variables, host and
  # database: bring it to the new ones, keys kept, and recreate the daemon.
  if grep -q -E '^KEYRING_|@keyring-pg-primary:|/keyring\?' "$ST/keyring.env"; then
    # Where both names are set, the new one is what the daemon used: keep it.
    awk -F= '{ k = $1; sub(/^KEYRING_/, "ARTIO_KEYRING_", k); if ($1 == k || !(k in seen)) { line[k] = k substr($0, length($1) + 1); if (!(k in seen)) order[++n] = k; seen[k] = 1; if ($1 == k) fixed[k] = 1 } }
         END { for (i = 1; i <= n; i++) print line[order[i]] }' "$ST/keyring.env" |
      sed -e 's#@keyring-pg-primary:#@artio-keyring-pg-primary:#' -e 's#:5432/keyring?#:5432/artio_keyring?#' > "$ST/keyring.env.new"
    (umask 077; mv "$ST/keyring.env.new" "$ST/keyring.env"); chmod 600 "$ST/keyring.env"
    docker rm -f artio-keyringd >/dev/null 2>&1 || true
  fi
  # artio-keyringd refuses every data call unless a service token is set
  # (ARTIO_KEYRING_API_TOKEN); an env file written before that check gains one, and
  # a container started without it is recreated. The extract presents it as
  # ARTIO_KEYRING_AUTH (env.sh).
  if ! grep -q '^ARTIO_KEYRING_API_TOKEN=' "$ST/keyring.env"; then
    (umask 077; echo "ARTIO_KEYRING_API_TOKEN=$(openssl rand -hex 32)" >> "$ST/keyring.env")
    docker rm -f artio-keyringd >/dev/null 2>&1 || true
  fi
  # A daemon from before secret files took its secrets as variables, which a
  # current one refuses: recreate it with the volume.
  if exists artio-keyringd && ! docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' artio-keyringd | grep -q artio-keyring-cred; then
    docker rm -f artio-keyringd >/dev/null 2>&1 || true
  fi
  if ! exists artio-keyringd; then
    # The image is named for the source it was built from: an image left by
    # an older checkout is another version's daemon, and reusing it ran one
    # that predated secret files ("ARTIO_KEYRING_DSN is required").
    KEYRING_IMAGE="xogtatech/artio-keyringd:src-$(cd "$KEYRING" && find . -path ./.git -prune -o -type f \( -name '*.go' -o -name go.mod -o -name go.sum -o -name Dockerfile \) -print | LC_ALL=C sort | xargs cat | openssl dgst -sha256 | awk '{print substr($NF, 1, 12)}')"
    docker image inspect "$KEYRING_IMAGE" >/dev/null 2>&1 || (cd "$KEYRING" && docker build -q -f deploy/Dockerfile -t "$KEYRING_IMAGE" . >/dev/null)
    docker volume create artio-keyring-index >/dev/null
    keyring_secrets
    docker run --rm --network artio-keyring-dr -v artio-keyring-cred:/run/secrets:ro --user 65532:65532 $KEYRING_SECRET_ENV \
      "$KEYRING_IMAGE" -migrate >/dev/null
    docker volume create artio-keyring-reveal >/dev/null
    reveal_policies && put_reveal artio-keyring-reveal "$ST/reverse/keyring-policy.json" || true
    # shellcheck disable=SC2046 # the $( ) adds the -reveal-policy flag and its value, or nothing; the split is intended
    docker run -d --name artio-keyringd --network artio-keyring-dr -p "127.0.0.1:$ARTIO_KEYRING_PORT:18090" -p "127.0.0.1:$ARTIO_KEYRING_ADMIN_PORT:18091" -v artio-keyring-index:/idx \
      -v artio-keyring-cred:/run/secrets:ro -v artio-keyring-reveal:/run/reveal:ro \
      --user 65532:65532 --cap-add IPC_LOCK --ulimit memlock=-1:-1 --memory "$KEYRING_MEM" $KEYRING_SECRET_ENV \
      "$KEYRING_IMAGE" -addr :18090 -admin-addr :18091 -index /idx/resolve.idx -kek-version "$(cat "$ST/keyring-kek-version" 2>/dev/null || echo 1)" \
      $( [ -f "$ST/reverse/keyring-policy.json" ] && echo -reveal-policy /run/reveal/reveal-policy.json ) \
      -dev-allow-plaintext >/dev/null   # one host, published on 127.0.0.1 only; a deployment passes -tls-cert/-tls-key
  else
    # The policy is rendered afresh at every start (grants are time-boxed);
    # a daemon started before reverse pipelines is recreated with it.
    if reveal_policies; then
      put_reveal artio-keyring-reveal "$ST/reverse/keyring-policy.json"
      if ! docker inspect -f '{{join .Args " "}}' artio-keyringd | grep -q -- -reveal-policy; then
        docker rm -f artio-keyringd >/dev/null; up_keyring; return
      fi
      running artio-keyringd && docker restart artio-keyringd >/dev/null
    fi
    start_if artio-keyringd
  fi
  for _ in $(seq 1 120); do curl -sf "http://127.0.0.1:$ARTIO_KEYRING_PORT/readyz" | grep -q '"ready":true' && return 0; sleep 2; done
  echo "  keyring not ready" >&2; return 1
}
down_keyring() { stop_if artio-keyringd artio-keyring-pg-standby artio-keyring-pg-primary; }

# artio-keyringd reads each secret from the file its NAME_FILE names and
# refuses the plain variable (it would need -allow-env-secrets, which the demo
# does not pass). keyring.env stays the one place the values are kept; each of
# its lines becomes a file in the artio-keyring-cred volume, owned by the
# daemon's uid and mode 0400, mounted read-only at /run/secrets. A value
# travels on stdin, never on a command line. KEYRING_SECRET_ENV is the
# NAME_FILE list the daemon is started with.
keyring_secrets() {
  docker volume create artio-keyring-cred >/dev/null
  KEYRING_SECRET_ENV=""
  while IFS='=' read -r name value; do
    case "$name" in ARTIO_KEYRING_*) ;; *) continue ;; esac
    printf '%s' "$value" | docker run --rm -i -v artio-keyring-cred:/s alpine sh -c \
      'umask 077 && cat > "/s/$1" && chown 65532:65532 /s "/s/$1" && chmod 0700 /s && chmod 0400 "/s/$1"' \
      put "$name" >/dev/null
    KEYRING_SECRET_ENV="$KEYRING_SECRET_ENV -e ${name}_FILE=/run/secrets/$name"
  done < "$ST/keyring.env"
}

# ----------------------------------------------------------------- custody --
# Artio Custody's own test environment (Vault, replicated Postgres, every service
# on its segmented network), plus the batch door forwarded to the host,
# which is where artio-extract reaches it.
#
# Every link inside the test environment is https, verified against the CA
# its up.sh makes (the tok-ca volume), tokenize's batch door among them. The
# forwarder is that link's client: it verifies tok-tokenize's certificate and
# name with that CA and serves the door on this machine's loopback only, as
# plain http, which artio-extract reaches under ARTIO_ALLOW_LOOPBACK_HTTP=1
# (env.sh). The certificate names tok-tokenize, not 127.0.0.1, so a
# forwarder that only relayed the bytes would leave nothing able to verify it.
# From Artio Custody v1.6.5 tokenize answers only a caller with a certificate
# its CA signed; the test environment makes the forwarder's (tok-client-batch).
# An environment an older Custody made has no such volume and asks for none.
up_batch_fwd() {
  BATCH_FWD_ARGS="tcp-listen:8081,fork,reuseaddr openssl:tok-tokenize:8081,cafile=/etc/tok-ca/ca.pem,verify=1"
  BATCH_FWD_MOUNT=""
  if docker volume inspect tok-client-batch >/dev/null 2>&1; then
    BATCH_FWD_ARGS="$BATCH_FWD_ARGS,cert=/etc/tok-client/client.pem,key=/etc/tok-client/client.key"
    BATCH_FWD_MOUNT="-v tok-client-batch:/etc/tok-client:ro"
  fi
  # One made by an older estate relays the bytes without TLS, or presents no
  # certificate: made again.
  if exists tok-batch-fwd && [ "$(docker inspect -f '{{join .Args " "}}' tok-batch-fwd)" != "$BATCH_FWD_ARGS" ]; then
    docker rm -f tok-batch-fwd >/dev/null
  fi
  if ! exists tok-batch-fwd; then
    # shellcheck disable=SC2086 # BATCH_FWD_ARGS is socat's two addresses, one word each; BATCH_FWD_MOUNT a flag and its value, or nothing
    docker run -d --name tok-batch-fwd --network tok-app -v tok-ca:/etc/tok-ca:ro $BATCH_FWD_MOUNT \
      -p "127.0.0.1:$ARTIO_CUSTODY_BATCH_PORT:8081" alpine/socat@sha256:c20bdf9720e300a0bf4995b28f795e45ff76ad1ad154a659e8e5f4e8e91e9ef6 $BATCH_FWD_ARGS >/dev/null
  else start_if tok-batch-fwd; fi
}
# Artio Custody's test environment builds its shard tools and reads its config
# through bind mounts of the repository. When the VM cannot open the
# repository's directory — macOS privacy denies the Virtualization VM the
# Desktop folder until it is granted in System Settings — a worktree of the
# same commit is checked out under ~/.artio/src, which the VM can read.
custody_src() {
  # A directory the VM is not given (Desktop without the privacy grant, or
  # /tmp under Docker Desktop) mounts as an empty one rather than failing, so
  # the check is for a file the checkout has.
  if docker run --rm -v "$CUSTODY":/x alpine test -f /x/go.work >/dev/null 2>&1; then echo "$CUSTODY"; return; fi
  W="$HOME/.artio/src/artio-custody"
  if [ ! -d "$W" ]; then mkdir -p "$HOME/.artio/src"; git -C "$CUSTODY" worktree add --detach "$W" HEAD >/dev/null 2>&1; fi
  echo "  custody: $CUSTODY is not readable by the VM (Desktop access); using worktree $W" >&2
  echo "$W"
}
# Its Vault is dev mode, in-memory: a stopped-and-started tok-vault comes
# back empty, so a restart goes through reseed.sh, which restores the same
# keys, policies and role ids from .testenv and starts the services again.
# An environment created before keys were kept cannot be reseeded and is
# recreated — its token vault with it, which is why keys are kept now.
up_custody() {
  stale_testenv tok-gateway 8080 "$ARTIO_CUSTODY_GATEWAY_PORT"
  stale_testenv tok-gateway 9464 "$ARTIO_CUSTODY_ADMIN_PORT"
  stale_testenv tok-vault 8200 "$ARTIO_CUSTODY_VAULT_PORT"
  republish tok-batch-fwd 8081 "$ARTIO_CUSTODY_BATCH_PORT"
  SRC=$(custody_src)
  if ! exists tok-gateway; then
    # up.sh begins with down.sh, which removes the tok-app network and the
    # tok-ca volume: the forwarder is on the one and mounts the other.
    docker rm -f tok-batch-fwd >/dev/null 2>&1 || true
    (cd "$SRC" && custody_ports bash deploy/testenv/up.sh >/dev/null)
  else
    start_if tok-vault tok-pg tok-pg-standby
    if [ -f "$SRC/.testenv/keys.env" ]; then (cd "$SRC" && bash deploy/testenv/reseed.sh >/dev/null)
    elif ! docker exec -e VAULT_ADDR=http://127.0.0.1:8210 tok-vault vault kv get -field=key secret/tokenization/dek >/dev/null 2>&1; then
      echo "  custody: Vault restarted with no keys kept; recreating the environment" >&2
      # The forwarder joins Artio Custody's app network and mounts its CA;
      # it must go before down.sh can remove them, or up.sh cannot make them again.
      docker rm -f tok-batch-fwd >/dev/null 2>&1 || true
      (cd "$SRC" && bash deploy/testenv/down.sh >/dev/null 2>&1; custody_ports bash deploy/testenv/up.sh >/dev/null)
    else start_if tok-hmac tok-vaultsvc tok-tokenize tok-gateway; fi
  fi
  up_batch_fwd
  wait_http "http://127.0.0.1:$ARTIO_CUSTODY_GATEWAY_PORT/health" custody 60
  # The gateway answering is not the vault answering: tokenize exits at
  # start if its standby is not yet streaming. Start it again if so, and
  # wait on the batch door the extracts actually use.
  [ "$(docker inspect -f '{{.State.Running}}' tok-tokenize 2>/dev/null)" = true ] || docker start tok-tokenize >/dev/null 2>&1 || true
  wait_http "http://127.0.0.1:$ARTIO_CUSTODY_BATCH_PORT/health" custody-batch-door 60
  # The gateway's reveal policy: the demo's grants and Artio Orchestra's
  # issuer, in place of the test environment's own.
  if reveal_policies; then
    put_reveal tok-conf "$ST/reverse/custody-policy.json"
    docker restart tok-gateway >/dev/null
    wait_http "http://127.0.0.1:$ARTIO_CUSTODY_GATEWAY_PORT/health" custody 60
  fi
}
down_custody() { stop_if tok-batch-fwd tok-gateway tok-tokenize tok-vaultsvc tok-hmac tok-pg-standby tok-pg tok-vault; }

# ------------------------------------------------------------ reverse path --
# Reverse pipelines (reverse/, artio-run's kind: reverse) read the lake back
# and deliver clear values on site. The vaults grant them per job and
# purpose: reverse/grants.json, rendered into each vault's reveal policy with
# Artio Orchestra's issuer (artio-orchestra/up.sh keeps its key and JWKS in
# .state/artio-orchestra/identity) as the one trusted issuer. The policy is
# rendered again every time a vault comes up, so a grant never lapses on an
# estate that was stopped for a week, and a change to grants.json (a second
# approver, a new consumer) takes effect at the next ./estate.sh up custody
# keyring.
IDENTITY="$ST/artio-orchestra/identity"
ISSUER_URL=https://orchestra.platform-demo.local/identity
reveal_policies() {
  [ -f "$IDENTITY/jwks.json" ] || { echo "  reveal: no Artio Orchestra issuer yet (bring up artio-orchestra first); the vaults keep their own policy" >&2; return 1; }
  mkdir -p "$ST/reverse"; chmod 700 "$ST/reverse"
  python3 "$D/reverse/policies.py" "$D/reverse/grants.json" "$ST/reverse" "$ISSUER_URL" orchestra-jwks.json
}
# Into a volume a daemon mounts read-only, owned by its uid, mode 0600: the
# policy names principals and the JWKS is public, but a vault refuses a
# policy anyone else could rewrite.
put_reveal() {  # <volume> <policy file>
  put_file() { docker run --rm -i -v "$1":/v alpine sh -c 'cat > "/v/$1" && chown 65532:65532 /v "/v/$1" && chmod 0600 "/v/$1"' put "$2" < "$3" >/dev/null; }
  put_file "$1" reveal-policy.json "$2"
  put_file "$1" orchestra-jwks.json "$IDENTITY/jwks.json"
}

# The settlement team's Postgres: the on-site database a reverse pipeline
# delivers chargebacks into. Its connections entry (env.sh) says it is on
# premises; its password is generated once into .state/settlement-dsn.
up_settlement() {
  if [ ! -f "$ST/settlement.env" ]; then
    (umask 077; echo "SETTLEMENT_PG_PASSWORD=$(openssl rand -hex 16)" > "$ST/settlement.env")
  fi
  pw=$(sed -n 's/^SETTLEMENT_PG_PASSWORD=//p' "$ST/settlement.env")
  (umask 077; echo "postgres://settlement:$pw@127.0.0.1:$ARTIO_SETTLEMENT_PG_PORT/settlement?sslmode=disable" > "$ST/settlement-dsn")
  if ! exists artio-settlement-pg; then
    printf '%s' "$pw" | docker run --rm -i -v artio-settlement-pg-pw:/s alpine sh -c 'cat > /s/pw && chmod 0444 /s/pw' >/dev/null
    docker run -d --name artio-settlement-pg -p "127.0.0.1:$ARTIO_SETTLEMENT_PG_PORT:5432" \
      -v artio-settlement-pg:/var/lib/postgresql/data -v artio-settlement-pg-pw:/run/pw:ro \
      -e POSTGRES_USER=settlement -e POSTGRES_DB=settlement -e POSTGRES_PASSWORD_FILE=/run/pw/pw \
      postgres:17-alpine >/dev/null
  else start_if artio-settlement-pg; fi
  for _ in $(seq 1 60); do docker exec artio-settlement-pg pg_isready -h 127.0.0.1 -U settlement -q 2>/dev/null && break; sleep 1; done
  # The table belongs to the settlement team, not to the pipeline: a reverse
  # pipeline writes rows into a table that exists, and creates nothing.
  docker exec -i artio-settlement-pg psql -q -U settlement -d settlement -v ON_ERROR_STOP=1 < "$D/reverse/settlement.sql"
}
down_settlement() { stop_if artio-settlement-pg; }

# ------------------------------------------------------------------ status --
status() {
  say "containers"
  docker stats --no-stream --format '  {{.Name}}\t{{.MemUsage}}' 2>/dev/null | sort || true
  say "host"
  for p in master-api scheduler outcome-consumer agent; do
    if [ -f "$ST/artio-orchestra/$p.pid" ] && kill -0 "$(cat "$ST/artio-orchestra/$p.pid")" 2>/dev/null; then echo "  artio-orchestra $p up"; fi
  done
  ps -ax -o rss,command | grep -E "artio-(run|extract|load|decode|etl)" | grep -v grep | awk '{printf "  %d MB %s\n",$1/1024,$2}' || true
  docker run --rm alpine sh -c 'free -m | sed -n 2p | awk "{print \"  vm used \" \$3 \" MB of \" \$2}"' 2>/dev/null || true
}

purge() {
  # Phase 0 stops what is up; a stop that fails is no reason to keep the
  # data it was protecting, and set -e would have left everything below undone.
  "$0" 0 || true
  (cd "$ARTIO" && bash deploy/marquez/marquez.sh down >/dev/null 2>&1) || true
  # -v: a container started with `docker run` keeps its data in an anonymous
  # volume, and `rm -f` alone leaves that behind — which is how a purge once
  # kept Artio Orchestra's whole run history.
  docker rm -f -v artio-orchestra-pg artio-keyringd tok-batch-fwd artio-settlement-pg >/dev/null 2>&1 || true
  (cd "$KEYRING" && sh deploy/testenv/down.sh >/dev/null 2>&1) || true
  (cd "$CUSTODY" && bash deploy/testenv/down.sh >/dev/null 2>&1) || true
  docker volume rm -f artio-keyring-index artio-keyring-cred artio-keyring-reveal artio-orchestra-pg artio-settlement-pg artio-settlement-pg-pw >/dev/null 2>&1 || true
  $COMPOSE -f "$COMPOSE_SRC" down -v >/dev/null 2>&1 || true
  $COMPOSE -f "$COMPOSE_OBS" down -v >/dev/null 2>&1 || true
  # Only the demo's own volumes, by name or with its compose projects above:
  # a `docker volume prune` here would take every other project's on this Mac.
  # The Vault's store and its AppRole ids survive a purge: a purge is the
  # demo starting from nothing, and the credentials the runs read are not
  # the demo's — they were put there by hand, once, and are not typed again.
  # The ports this machine moved (ports.sh) are the machine's, not the
  # demo's, and survive too.
  [ -f "$ST/ports.env" ] && ports=$(cat "$ST/ports.env") || ports=""
  if [ -d "$ST/vault" ]; then
    # Moved aside, not copied: a copy makes this user the owner of the
    # store's files, and the Vault, which runs as its own user and wrote
    # them, could no longer read them (Docker on Linux enforces that).
    keep="$ST.vault-kept"; rm -rf "$keep"; mv "$ST/vault" "$keep"
    rm -rf "$ST"; mkdir -p "$ST"; mv "$keep" "$ST/vault"
    [ -n "$ports" ] && printf '%s\n' "$ports" > "$ST/ports.env"
    echo "purged: every container, volume and .state of the demo — the Vault's store kept"
  else
    rm -rf "$ST"
    [ -n "$ports" ] && { mkdir -p "$ST"; printf '%s\n' "$ports" > "$ST/ports.env"; }
    echo "purged: every container, volume and .state of the demo"
  fi
}

case "${1:-}" in
  status) status; exit 0 ;;
  purge)  purge; exit 0 ;;
  # Named services only, nothing stopped: for runs whose sources are not the
  # phases' (scale-gcp/ brings its own Postgres profile in place of Oracle).
  up)     shift; reserve_ports; for s in "$@"; do check_ports "$s"; "up_$(echo "$s" | tr - _)"; echo "  up $s"; done; exit 0 ;;
  down)   shift; for s in "$@"; do "down_$(echo "$s" | tr - _)"; done; exit 0 ;;
  0|1|2|3|4|5|6) ;;
  *) sed -n 2,20p "$0"; exit 2 ;;
esac
want=$(phase_services "$1")
say "phase $1: $( [ -n "$want" ] && echo "$want" || echo nothing )"
# Stop first, so the memory is free before anything new starts.
for s in $ALL; do
  if ! has "$want" "$s"; then "down_$(echo "$s" | tr - _)"; fi
done
reserve_ports
for s in $want; do check_ports "$s"; done
for s in $want; do "up_$(echo "$s" | tr - _)"; echo "  up $s"; done
status
