#!/bin/sh
# The estate as phases: each phase names exactly the services it needs, and
# bringing the estate to a phase starts those and STOPS everything else.
#
#   ./estate.sh 1        the constant plane: Artio Orchestra (API, console), the lake, metrics, lineage, the authoring UI
#   ./estate.sh 2        + Oracle and Artio Keyring      (the customer profile)
#   ./estate.sh 3        + Artio Custody                 (the card feed)
#   ./estate.sh 4        + the branch Postgres     (aggregation, the dimension)
#   ./estate.sh 5        the constant plane without the authoring UI (evidence)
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
. "$D/ports.sh"   # ARTIO_ORCHESTRA_PORT, ARTIO_LAKE_PORT: set once, kept
KEYRING_MEM=${KEYRING_MEM:-6g}

# What each phase needs. Everything not named is stopped.
phase_services() {
  case "$1" in
    0) echo "" ;;
    1) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring" ;;
    2) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring oracle keyring" ;;
    3) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring custody" ;;
    4) echo "artio-orchestra-db lake obs lineage artio-orchestra vault authoring src-pg kafka keyring" ;;
    5) echo "artio-orchestra-db lake obs lineage artio-orchestra vault" ;;
    *) echo "estate.sh: no phase $1" >&2; exit 2 ;;
  esac
}
ALL="artio-orchestra-db lake obs lineage artio-orchestra vault authoring oracle keyring custody src-pg kafka mysql mariadb mssql db2 sybase hana mongodb"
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
    artio-orchestra-db) echo "artio-orchestra-pg 5455" ;;
    lake)       echo "artio-minio $ARTIO_LAKE_PORT 8182 8183" ;;
    obs)        echo "observability-grafana-1 3000 3200 4317 4318 8888 9090 9093" ;;
    lineage)    echo "artio-marquez-api 3001 5051 5052" ;;
    vault)      echo "artio-vault ${VAULT_PORT:-18300}" ;;
    oracle)     echo "artio-src-oracle 55544" ;;
    keyring)    echo "artio-keyringd 5456 5457 18090 18091" ;;
    custody)    echo "tok-gateway 18081 18200 18500 19464" ;;
    src-pg)     echo "artio-src-pg 5433" ;;
    kafka)      echo "artio-src-kafka 9094" ;;
    mysql)      echo "artio-src-mysql 55541" ;;
    mariadb)    echo "artio-src-mariadb 55542" ;;
    mssql)      echo "artio-src-mssql 55543" ;;
    db2)        echo "artio-src-db2 55545" ;;
    sybase)     echo "artio-src-sybase 55546" ;;
    hana)       echo "artio-src-hana 55547" ;;
    mongodb)    echo "artio-src-mongodb 55548" ;;
  esac
}
port_free() { python3 -c 'import socket, sys; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1])))' "$1" 2>/dev/null; }
port_holder() {
  { lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null | awk 'NR > 1 {print $1 ":" $2; exit}'; } | grep . ||
    netstat -anv -p tcp 2>/dev/null | awk -v p="[.:]$1\$" '$4 ~ p && /LISTEN/ {for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/ && $i !~ /^[0-9.]/) {print $i; exit}}'
}
# The EHR engines publish 55541-55548, inside Linux's ephemeral range
# (32768-60999). In the Docker VM every connection forwarded from this Mac to
# a published port is a loopback connection from a random port of that range,
# so under load one now and then sat on 55544 the moment Oracle started:
# "failed to bind host port 127.0.0.1:55544: address already in use", and the
# failed start left the container without its network, so every later start
# died with ORA-00600 [ksipc: no private ips avail]. Reserving the ports keeps
# the kernel from handing them out. The VM forgets on restart, so every run
# sets it; a privileged container on the VM's network reaches its sysctl on
# Colima and Docker Desktop alike.
RESERVED_PORTS=55541-55548
reserve_ports() {
  docker run --rm --privileged --net=host --user 0 --entrypoint sh curlimages/curl:8.10.1 -c '
    f=/proc/sys/net/ipv4/ip_local_reserved_ports; cur=$(cat $f)
    case ",$cur," in *",$1,"*) exit 0 ;; esac
    echo "${cur:+$cur,}$1" > $f' sh "$RESERVED_PORTS" >/dev/null 2>&1 ||
    echo "  warning: could not reserve ports $RESERVED_PORTS in the Docker VM; an engine may fail to start under load" >&2
}
check_ports() {  # <service>: refuse to start it on ports another program holds
  set -- $(service_ports "$1") ; [ $# -gt 0 ] || return 0
  owner=$1; shift
  running "$owner" && return 0
  for port in "$@"; do
    if ! port_free "$port"; then
      echo "estate.sh: port $port is held by $(port_holder "$port" || echo 'another program'), and the demo needs it. Stop that program, or see GUIDE.md section 1 for the ports the demo can move (ARTIO_ORCHESTRA_PORT, ARTIO_LAKE_PORT)." >&2
      exit 1
    fi
  done
}
wait_http() { for _ in $(seq 1 "${3:-60}"); do curl -sf "$1" >/dev/null 2>&1 && return 0; sleep 2; done; echo "  $2 not ready" >&2; return 1; }

# ---------------------------------------------------------------- artio-orchestra-db --
# Artio Orchestra's bus and registry. Its own Postgres, so no other service's database
# doubles as Artio Orchestra's and stopping that service cannot take Artio Orchestra down.
up_artio_orchestra_db() {
  if ! exists artio-orchestra-pg; then
    docker run -d --name artio-orchestra-pg -p 127.0.0.1:5455:5432 -e POSTGRES_PASSWORD=dev -e POSTGRES_DB=artio-orchestra postgres:17-alpine >/dev/null
  else start_if artio-orchestra-pg; fi
  for _ in $(seq 1 30); do docker exec artio-orchestra-pg pg_isready -U postgres -q 2>/dev/null && break; sleep 1; done
}
down_artio_orchestra_db() { stop_if artio-orchestra-pg; }

# -------------------------------------------------------------------- lake --
# The sources compose file joins an external network so benchmarks elsewhere
# can reach the same containers; it has to exist before compose will start.
up_lake() {
  docker network inspect artiobench >/dev/null 2>&1 || docker network create artiobench >/dev/null
  $COMPOSE -f "$COMPOSE_SRC" up -d minio minio-init iceberg-rest iceberg-rest-b 2>&1 | grep -iv "^\s*$\|running\|created\|started\|pulled" || true
  wait_http http://localhost:8182/v1/config lake
  # The second catalog over the second bucket: the local stand-in for a
  # second cloud, so a load committed into two catalogs is proven here first.
  wait_http http://localhost:8183/v1/config lake-b
}
down_lake() { stop_if artio-iceberg-rest-b artio-iceberg-rest artio-minio; }

# --------------------------------------------------------------------- obs --
up_obs()   { $COMPOSE -f "$COMPOSE_OBS" up -d >/dev/null 2>&1; wait_http http://127.0.0.1:9093/-/ready pushgateway; }
down_obs() { stop_if observability-grafana-1 observability-prometheus-1 observability-pushgateway-1 observability-tempo-1 observability-otel-collector-1; }

# ----------------------------------------------------------------- lineage --
# Marquez, the OpenLineage collector every artio-run reports to; its web UI
# on :3001 because Grafana holds :3000. The images are amd64 and run under
# emulation on this Mac, so the first healthcheck takes a couple of minutes.
up_lineage() {
  if ! exists artio-marquez-api; then (cd "$ARTIO" && MARQUEZ_WEB_PORT=3001 bash deploy/marquez/marquez.sh up >/dev/null)
  else start_if artio-marquez-db artio-marquez-api artio-marquez-web; fi
  wait_http http://localhost:5052/healthcheck marquez 90 || true
}
down_lineage() { stop_if artio-marquez-web artio-marquez-api artio-marquez-db; }

# --------------------------------------------------------------- authoring --
# artio's authoring plane on the host: the API on :8081 (the classifier and
# artio-run validate live behind it) and the UI on :5173.
up_authoring() {
  mkdir -p "$ST/authoring"
  if ! curl -sf http://127.0.0.1:8081/v1/health >/dev/null 2>&1 && ! curl -sf http://127.0.0.1:8081/docs >/dev/null 2>&1; then
    ( . "$D/env.sh"; cd "$ARTIO/artio-ingest-api"; export PATH="$HOME/.artio/bin:$PATH"
      # Where an onboarding hands its confirmed pipelines: this machine's
      # Orchestra, its agent, the demo's runner, and a directory of its own.
      export ARTIO_ORCHESTRA_URL="http://127.0.0.1:$ARTIO_ORCHESTRA_PORT" ARTIO_ORCHESTRA_PROJECT=retail-banking \
        ARTIO_ORCHESTRA_TENANT=xogta ARTIO_ORCHESTRA_ENVIRONMENT=platform-demo \
        ARTIO_ORCHESTRA_RUNNER="$D/artio-orchestra/run-job.sh ingest" ARTIO_PIPELINES_DIR="$ST/pipelines" \
        ARTIO_BIN="$HOME/.artio/bin"
      exec nohup .venv/bin/uvicorn --app-dir src artio_ingest_api.app:app --host 127.0.0.1 --port 8081 > "$ST/authoring/api.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/api.pid"
  fi
  if ! curl -sf http://127.0.0.1:5173/ >/dev/null 2>&1; then
    ( cd "$ARTIO/artio-ingest-ui"; exec nohup npm run dev -- --host 127.0.0.1 > "$ST/authoring/ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/ui.pid"
  fi
  # artio-etl's editor and its control plane: the pipelines in etl/, every
  # save judged by artio-etl. Part of the authoring plane since the day the
  # editor's picker came up empty because the control plane was not running.
  if ! curl -sf http://127.0.0.1:8000/v1/pipelines >/dev/null 2>&1; then
    ( cd "$D"; exec nohup python3 "$X/artio-etl/services/api/control_plane.py" --pipelines etl --connections etl/connections.json --manifests evidence/etl --port 8000 > "$ST/authoring/control-plane.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/control-plane.pid"
  fi
  if ! curl -sf http://127.0.0.1:5175/ >/dev/null 2>&1; then
    ( cd "$X/artio-etl/ui"; exec nohup npm run dev -- --host 127.0.0.1 --port 5175 > "$ST/authoring/etl-ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/etl-ui.pid"
  fi
  wait_http http://127.0.0.1:5173/ artio-ingest-ui 30 && wait_http http://127.0.0.1:8081/docs artio-ingest-api 90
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
}

# ------------------------------------------------------------------- vault --
# The estate's HashiCorp Vault: every credential the runs read, by reference.
up_vault()   { "$D/vault/up.sh" >/dev/null && echo "  vault up"; }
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
  if ! curl -sf http://127.0.0.1:5174/ >/dev/null 2>&1; then
    mkdir -p "$ST/artio-orchestra"
    mkdir -p "$ST/artio-orchestra/logs"
    ( cd "$X/artio-orchestra/ui"; export ARTIO_ORCHESTRA_API="http://127.0.0.1:$ARTIO_ORCHESTRA_PORT"; exec nohup npm run dev -- --host 127.0.0.1 --port 5174 > "$ST/artio-orchestra/logs/console.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/artio-orchestra/console.pid"
    wait_http http://127.0.0.1:5174/ artio-orchestra-console 30 || true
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
up_src_pg()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-pg >/dev/null 2>&1; for _ in $(seq 1 30); do docker exec artio-src-pg pg_isready -U artio -d sourcedb -q 2>/dev/null && return 0; sleep 1; done; return 1; }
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
  if ! exists artio-keyring-pg-primary; then
    (cd "$KEYRING" && sh deploy/testenv/up.sh >/dev/null)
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
    docker image inspect xogtatech/artio-keyringd >/dev/null 2>&1 || (cd "$KEYRING" && docker build -q -f deploy/Dockerfile -t xogtatech/artio-keyringd . >/dev/null)
    docker volume create artio-keyring-index >/dev/null
    keyring_secrets
    docker run --rm --network artio-keyring-dr -v artio-keyring-cred:/run/secrets:ro --user 65532:65532 $KEYRING_SECRET_ENV \
      xogtatech/artio-keyringd -migrate >/dev/null
    docker run -d --name artio-keyringd --network artio-keyring-dr -p 127.0.0.1:18090:18090 -p 127.0.0.1:18091:18091 -v artio-keyring-index:/idx \
      -v artio-keyring-cred:/run/secrets:ro \
      --user 65532:65532 --cap-add IPC_LOCK --ulimit memlock=-1:-1 --memory "$KEYRING_MEM" $KEYRING_SECRET_ENV \
      xogtatech/artio-keyringd -addr :18090 -admin-addr :18091 -index /idx/resolve.idx -kek-version 1 \
      -dev-allow-plaintext >/dev/null   # one host, published on 127.0.0.1 only; a deployment passes -tls-cert/-tls-key
  else start_if artio-keyringd; fi
  for _ in $(seq 1 120); do curl -sf http://127.0.0.1:18090/readyz | grep -q '"ready":true' && return 0; sleep 2; done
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
# Artio Custody's test environment builds its shard tools and reads its config
# through bind mounts of the repository. When the VM cannot open the
# repository's directory — macOS privacy denies the Virtualization VM the
# Desktop folder until it is granted in System Settings — a worktree of the
# same commit is checked out under ~/.artio/src, which the VM can read.
custody_src() {
  if docker run --rm -v "$CUSTODY":/x alpine ls /x >/dev/null 2>&1; then echo "$CUSTODY"; return; fi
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
  SRC=$(custody_src)
  if ! exists tok-gateway; then (cd "$SRC" && bash deploy/testenv/up.sh >/dev/null)
  else
    start_if tok-vault tok-pg tok-pg-standby
    if [ -f "$SRC/.testenv/keys.env" ]; then (cd "$SRC" && bash deploy/testenv/reseed.sh >/dev/null)
    elif ! docker exec -e VAULT_ADDR=http://127.0.0.1:8200 tok-vault vault kv get -field=key secret/tokenization/dek >/dev/null 2>&1; then
      echo "  custody: Vault restarted with no keys kept; recreating the environment" >&2
      # The forwarder joins Artio Custody's app network; it must go before down.sh
      # can remove that network, or up.sh cannot create it again.
      docker rm -f tok-batch-fwd >/dev/null 2>&1 || true
      (cd "$SRC" && bash deploy/testenv/down.sh >/dev/null 2>&1; bash deploy/testenv/up.sh >/dev/null)
    else start_if tok-hmac tok-vaultsvc tok-tokenize tok-gateway; fi
  fi
  if ! exists tok-batch-fwd; then
    docker run -d --name tok-batch-fwd --network tok-app -p 127.0.0.1:18081:8081 alpine/socat tcp-listen:8081,fork,reuseaddr tcp:tok-tokenize:8081 >/dev/null
  else start_if tok-batch-fwd; fi
  wait_http http://127.0.0.1:18500/health custody 60
  # The gateway answering is not the vault answering: tokenize exits at
  # start if its standby is not yet streaming. Start it again if so, and
  # wait on the batch door the extracts actually use.
  [ "$(docker inspect -f '{{.State.Running}}' tok-tokenize 2>/dev/null)" = true ] || docker start tok-tokenize >/dev/null 2>&1 || true
  wait_http http://127.0.0.1:18081/health custody-batch-door 60
}
down_custody() { stop_if tok-batch-fwd tok-gateway tok-tokenize tok-vaultsvc tok-hmac tok-pg-standby tok-pg tok-vault; }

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
  docker rm -f -v artio-orchestra-pg artio-keyringd tok-batch-fwd >/dev/null 2>&1 || true
  (cd "$KEYRING" && sh deploy/testenv/down.sh >/dev/null 2>&1) || true
  (cd "$CUSTODY" && bash deploy/testenv/down.sh >/dev/null 2>&1) || true
  docker volume rm -f artio-keyring-index artio-keyring-cred >/dev/null 2>&1 || true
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
  0|1|2|3|4|5) ;;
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
