#!/bin/sh
# The estate as phases: each phase names exactly the services it needs, and
# bringing the estate to a phase starts those and STOPS everything else.
#
#   ./estate.sh 1        the constant plane: Raaga (API, console), the lake, metrics, lineage, the authoring UI
#   ./estate.sh 2        + Oracle and Keyring      (the customer profile)
#   ./estate.sh 3        + Custody                 (the card feed)
#   ./estate.sh 4        + the branch Postgres     (aggregation, the dimension)
#   ./estate.sh 5        the constant plane without the authoring UI (evidence)
#   ./estate.sh 0        nothing at all
#   ./estate.sh status   what is up, and what it costs
#
# Stopping is the point. The whole estate is 14 GB in the Docker VM and the
# two heavy host processes (snook-extract on the profile, snook-etl on the
# feed) are 3 GB each; no phase needs more than 7 GB of it. A service that
# the next step does not use is stopped, not left running, and its data
# stays in its volume for the next time it is needed. Raaga runs this
# script itself between jobs (see raaga/register.py), so the DAG carries the
# lifecycle rather than a person remembering it.
#
# Stopped means `docker stop`: memory freed, data kept. `./estate.sh purge`
# is the only thing here that deletes.
set -eu
D=$(cd "$(dirname "$0")" && pwd)
X=$(cd "$D/../../.." && pwd)                       # XogtaTech
SNOOK="$X/snook"; KEYRING="$X/keyring"; CUSTODY="$X/snook-custody"
COMPOSE_SRC="$SNOOK/deploy/blogstack/docker-compose.yml"
COMPOSE_OBS="$SNOOK/deploy/observability/docker-compose.yml"
# The Compose plugin is not installed on this machine; the standalone binary is.
if docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"; else COMPOSE="docker-compose"; fi
ST="$D/.state"; mkdir -p "$ST"; chmod 700 "$ST"
KEYRING_MEM=${KEYRING_MEM:-6g}

# What each phase needs. Everything not named is stopped.
phase_services() {
  case "$1" in
    0) echo "" ;;
    1) echo "raaga-db lake obs lineage raaga vault authoring" ;;
    2) echo "raaga-db lake obs lineage raaga vault authoring oracle keyring" ;;
    3) echo "raaga-db lake obs lineage raaga vault authoring custody" ;;
    4) echo "raaga-db lake obs lineage raaga vault authoring src-pg kafka keyring" ;;
    5) echo "raaga-db lake obs lineage raaga vault" ;;
    *) echo "estate.sh: no phase $1" >&2; exit 2 ;;
  esac
}
ALL="raaga-db lake obs lineage raaga vault authoring oracle keyring custody src-pg kafka"
has() { case " $1 " in *" $2 "*) return 0;; esac; return 1; }
say() { printf '\033[1m%s\033[0m\n' "$*"; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
exists()  { docker inspect "$1" >/dev/null 2>&1; }
start_if() { for c in "$@"; do if exists "$c" && ! running "$c"; then docker start "$c" >/dev/null; fi; done; return 0; }
stop_if()  { for c in "$@"; do running "$c" && docker stop "$c" >/dev/null && echo "  stopped $c"; done; return 0; }
wait_http() { for _ in $(seq 1 "${3:-60}"); do curl -sf "$1" >/dev/null 2>&1 && return 0; sleep 2; done; echo "  $2 not ready" >&2; return 1; }

# ---------------------------------------------------------------- raaga-db --
# Raaga's bus and registry. Its own Postgres, so no other service's database
# doubles as Raaga's and stopping that service cannot take Raaga down.
up_raaga_db() {
  if ! exists raaga-pg; then
    docker run -d --name raaga-pg -p 5455:5432 -e POSTGRES_PASSWORD=dev -e POSTGRES_DB=raaga postgres:17-alpine >/dev/null
  else start_if raaga-pg; fi
  for _ in $(seq 1 30); do docker exec raaga-pg pg_isready -U postgres -q 2>/dev/null && break; sleep 1; done
}
down_raaga_db() { stop_if raaga-pg; }

# -------------------------------------------------------------------- lake --
# The sources compose file joins an external network so benchmarks elsewhere
# can reach the same containers; it has to exist before compose will start.
up_lake() {
  docker network inspect snookbench >/dev/null 2>&1 || docker network create snookbench >/dev/null
  $COMPOSE -f "$COMPOSE_SRC" up -d minio minio-init iceberg-rest iceberg-rest-b 2>&1 | grep -iv "^\s*$\|running\|created\|started\|pulled" || true
  wait_http http://localhost:8182/v1/config lake
  # The second catalog over the second bucket: the local stand-in for a
  # second cloud, so a load committed into two catalogs is proven here first.
  wait_http http://localhost:8183/v1/config lake-b
}
down_lake() { stop_if snook-iceberg-rest-b snook-iceberg-rest snook-minio; }

# --------------------------------------------------------------------- obs --
up_obs()   { $COMPOSE -f "$COMPOSE_OBS" up -d >/dev/null 2>&1; wait_http http://127.0.0.1:9093/-/ready pushgateway; }
down_obs() { stop_if observability-grafana-1 observability-prometheus-1 observability-pushgateway-1 observability-tempo-1 observability-otel-collector-1; }

# ----------------------------------------------------------------- lineage --
# Marquez, the OpenLineage collector every snook-run reports to; its web UI
# on :3001 because Grafana holds :3000. The images are amd64 and run under
# emulation on this Mac, so the first healthcheck takes a couple of minutes.
up_lineage() {
  if ! exists snook-marquez-api; then (cd "$SNOOK" && MARQUEZ_WEB_PORT=3001 sh deploy/marquez/marquez.sh up >/dev/null)
  else start_if snook-marquez-db snook-marquez-api snook-marquez-web; fi
  wait_http http://localhost:5052/healthcheck marquez 90 || true
}
down_lineage() { stop_if snook-marquez-web snook-marquez-api snook-marquez-db; }

# --------------------------------------------------------------- authoring --
# snook's authoring plane on the host: the API on :8081 (the classifier and
# snook-run validate live behind it) and the UI on :5173.
up_authoring() {
  mkdir -p "$ST/authoring"
  if ! curl -sf http://127.0.0.1:8081/v1/health >/dev/null 2>&1 && ! curl -sf http://127.0.0.1:8081/docs >/dev/null 2>&1; then
    ( . "$D/env.sh"; cd "$SNOOK/snook-api"; export PATH="$HOME/.snook/bin:$PATH"
      exec nohup .venv/bin/uvicorn --app-dir src snook_api.app:app --host 127.0.0.1 --port 8081 > "$ST/authoring/api.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/api.pid"
  fi
  if ! curl -sf http://127.0.0.1:5173/ >/dev/null 2>&1; then
    ( cd "$SNOOK/snook-ui"; exec nohup npm run dev -- --host 127.0.0.1 > "$ST/authoring/ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/ui.pid"
  fi
  # snooketl's editor and its control plane: the pipelines in etl/, every
  # save judged by snook-etl. Part of the authoring plane since the day the
  # editor's picker came up empty because the control plane was not running.
  if ! curl -sf http://127.0.0.1:8000/v1/pipelines >/dev/null 2>&1; then
    ( cd "$D"; exec nohup python3 "$X/snooketl/services/api/control_plane.py" --pipelines etl --connections etl/connections.json --manifests evidence/etl --port 8000 > "$ST/authoring/control-plane.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/control-plane.pid"
  fi
  if ! curl -sf http://127.0.0.1:5175/ >/dev/null 2>&1; then
    ( cd "$X/snooketl/ui"; exec nohup npm run dev -- --host 127.0.0.1 --port 5175 > "$ST/authoring/etl-ui.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/authoring/etl-ui.pid"
  fi
  wait_http http://127.0.0.1:5173/ snook-ui 30 && wait_http http://127.0.0.1:8081/docs snook-api 90
  # The lake, as the authoring plane knows it: by name, with its properties
  # held in an environment variable the API reads at run time. Registered
  # once; the API answers 409 thereafter.
  curl -s -o /dev/null -X POST http://127.0.0.1:8081/v1/catalogs -H 'Content-Type: application/json' \
    -d '{"name":"minio-lake","provider":"rest","uri":"http://localhost:8182","props_ref":"env:CATALOG_PROPS","landed_prefix":"s3://warehouse/landed","environment":"dev"}'
}
down_authoring() {
  for p in api ui control-plane etl-ui; do
    if [ -f "$ST/authoring/$p.pid" ]; then kill "$(cat "$ST/authoring/$p.pid")" 2>/dev/null && echo "  stopped $p"; rm -f "$ST/authoring/$p.pid"; fi
  done
  pkill -f "uvicorn snook_api.app:app" 2>/dev/null || true
  pkill -f "snook-ui/node_modules/.bin/vite" 2>/dev/null || true
}

# ------------------------------------------------------------------- vault --
# The estate's HashiCorp Vault: every credential the runs read, by reference.
up_vault()   { "$D/vault/up.sh" >/dev/null && echo "  vault up"; }
down_vault() { "$D/vault/down.sh"; }

# ------------------------------------------------------------------- raaga --
# Host processes. Raaga is in every phase but 0, and this script is what
# Raaga runs between jobs, so it must never stop Raaga from inside a job:
# down_raaga is reached only from `estate.sh 0` at a shell.
up_raaga() {
  # When the master runs in a cloud (raaga/up-cloud.sh), a dead health check
  # means the tunnel to it dropped, not that the master is gone: the tunnel
  # is opened again. Starting the local master beside the cloud one gave
  # the estate two schedulers for a quarter of an hour (README finding 70).
  if [ -f "$ST/raaga/mode" ] && [ "$(cat "$ST/raaga/mode")" = cloud ]; then
    curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 || "$D/raaga/forward-cloud.sh" >/dev/null
    return 0
  fi
  curl -sf http://127.0.0.1:8080/health/ready >/dev/null 2>&1 || "$D/raaga/up.sh" >/dev/null
  # The console: Raaga's own UI, proxying /api to the Master.
  if ! curl -sf http://127.0.0.1:5174/ >/dev/null 2>&1; then
    mkdir -p "$ST/raaga"
    mkdir -p "$ST/raaga/logs"
    ( cd "$X/raaga/ui"; exec nohup npm run dev -- --host 127.0.0.1 --port 5174 > "$ST/raaga/logs/console.log" 2>&1 < /dev/null ) &
    echo $! > "$ST/raaga/console.pid"
    wait_http http://127.0.0.1:5174/ raaga-console 30 || true
  fi
}
down_raaga() {
  "$D/raaga/down.sh" >/dev/null 2>&1 || true
  [ -f "$ST/raaga/console.pid" ] && kill "$(cat "$ST/raaga/console.pid")" 2>/dev/null; rm -f "$ST/raaga/console.pid"
  pkill -f "raaga/ui/node_modules/.bin/vite" 2>/dev/null || true
  echo "  stopped raaga"
}

# ------------------------------------------------------------------ oracle --
up_oracle() {
  $COMPOSE -f "$COMPOSE_SRC" up -d source-oracle >/dev/null 2>&1
  for _ in $(seq 1 90); do docker exec snook-src-oracle sh -c 'echo "select 1 from dual;" | sqlplus -s system/snook@localhost/FREEPDB1' 2>/dev/null | grep -q 1 && return 0; sleep 2; done
  echo "  oracle not ready" >&2; return 1
}
down_oracle() { stop_if snook-src-oracle; }

# ------------------------------------------------------------------ src-pg --
up_src_pg()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-pg >/dev/null 2>&1; for _ in $(seq 1 30); do docker exec snook-src-pg pg_isready -U snook -d sourcedb -q 2>/dev/null && return 0; sleep 1; done; return 1; }
down_src_pg() { stop_if snook-src-pg; }

# ------------------------------------------------------------------- kafka --
# The stream source: one broker, its topics kept across phases on the
# container's own disk, so what a producer wrote yesterday is still there for
# the window that reads it today.
up_kafka()   { $COMPOSE -f "$COMPOSE_SRC" up -d source-kafka >/dev/null 2>&1; for _ in $(seq 1 60); do docker exec snook-src-kafka /opt/kafka/bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092 >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
down_kafka() { stop_if snook-src-kafka; }

# ----------------------------------------------------------------- keyring --
# The replicated pair from keyring's own test environment, and keyvaultd on
# top of it with a cgroup cap: the heap policy holds it under 3 GB, so a cap
# at 6 GB turns any regression into a fast kill rather than a slow squeeze.
# Its KEKs are generated once into .state/keyring.env (mode 600) and never
# printed; the restricted capability lives only in that file.
up_keyring() {
  if ! exists keyring-pg-primary; then
    (cd "$KEYRING" && zsh deploy/testenv/up.sh >/dev/null)
  else start_if keyring-pg-primary keyring-pg-standby; fi
  if [ ! -f "$ST/keyring.env" ]; then
    umask 077
    {
      echo "KEYRING_DSN=postgres://postgres:dev@keyring-pg-primary:5432/keyring?sslmode=disable"
      echo "KEYRING_KEK=$(openssl rand -hex 32)"
      echo "KEYRING_KEK_RESTRICTED=$(openssl rand -hex 32)"
      echo "KEYRING_RESTRICTED_CAPABILITY=$(openssl rand -hex 24)"
    } > "$ST/keyring.env"
  fi
  # keyvaultd refuses every data call unless a service token is set
  # (KEYRING_API_TOKEN); an env file written before that check gains one, and
  # a container started without it is recreated. The extract presents it as
  # SNOOK_KEYRING_AUTH (env.sh).
  if ! grep -q '^KEYRING_API_TOKEN=' "$ST/keyring.env"; then
    (umask 077; echo "KEYRING_API_TOKEN=$(openssl rand -hex 32)" >> "$ST/keyring.env")
    docker rm -f keyring-keyvaultd >/dev/null 2>&1 || true
  fi
  if ! exists keyring-keyvaultd; then
    docker image inspect keyring/keyvaultd >/dev/null 2>&1 || (cd "$KEYRING" && docker build -q -f deploy/Dockerfile -t keyring/keyvaultd . >/dev/null)
    docker volume create keyring-index >/dev/null
    docker run --rm --network keyring-dr --env-file "$ST/keyring.env" keyring/keyvaultd -migrate >/dev/null
    docker run -d --name keyring-keyvaultd --network keyring-dr -p 18090:18090 -p 18091:18091 -v keyring-index:/idx \
      --user 65532:65532 --cap-add IPC_LOCK --ulimit memlock=-1:-1 --memory "$KEYRING_MEM" --env-file "$ST/keyring.env" \
      keyring/keyvaultd -addr :18090 -admin-addr :18091 -index /idx/resolve.idx -kek-version 1 >/dev/null
  else start_if keyring-keyvaultd; fi
  for _ in $(seq 1 120); do curl -sf http://127.0.0.1:18090/readyz | grep -q '"ready":true' && return 0; sleep 2; done
  echo "  keyring not ready" >&2; return 1
}
down_keyring() { stop_if keyring-keyvaultd keyring-pg-standby keyring-pg-primary; }

# ----------------------------------------------------------------- custody --
# Custody's own test environment (Vault, replicated Postgres, every service
# on its segmented network), plus the batch door forwarded to the host,
# which is where snook-extract reaches it.
# Custody's test environment builds its shard tools and reads its config
# through bind mounts of the repository. When the VM cannot open the
# repository's directory — macOS privacy denies the Virtualization VM the
# Desktop folder until it is granted in System Settings — a worktree of the
# same commit is checked out under ~/.snook/src, which the VM can read.
custody_src() {
  if docker run --rm -v "$CUSTODY":/x alpine ls /x >/dev/null 2>&1; then echo "$CUSTODY"; return; fi
  W="$HOME/.snook/src/snook-custody"
  if [ ! -d "$W" ]; then mkdir -p "$HOME/.snook/src"; git -C "$CUSTODY" worktree add --detach "$W" HEAD >/dev/null 2>&1; fi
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
      # The forwarder joins Custody's app network; it must go before down.sh
      # can remove that network, or up.sh cannot create it again.
      docker rm -f tok-batch-fwd >/dev/null 2>&1 || true
      (cd "$SRC" && bash deploy/testenv/down.sh >/dev/null 2>&1; bash deploy/testenv/up.sh >/dev/null)
    else start_if tok-hmac tok-vaultsvc tok-tokenize tok-gateway; fi
  fi
  if ! exists tok-batch-fwd; then
    docker run -d --name tok-batch-fwd --network tok-app -p 18081:8081 alpine/socat tcp-listen:8081,fork,reuseaddr tcp:tok-tokenize:8081 >/dev/null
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
    if [ -f "$ST/raaga/$p.pid" ] && kill -0 "$(cat "$ST/raaga/$p.pid")" 2>/dev/null; then echo "  raaga $p up"; fi
  done
  ps -ax -o rss,command | grep -E "snook-(run|extract|load|decode|etl)" | grep -v grep | awk '{printf "  %d MB %s\n",$1/1024,$2}' || true
  docker run --rm alpine sh -c 'free -m | sed -n 2p | awk "{print \"  vm used \" \$3 \" MB of \" \$2}"' 2>/dev/null || true
}

purge() {
  # Phase 0 stops what is up; a stop that fails is no reason to keep the
  # data it was protecting, and set -e would have left everything below undone.
  "$0" 0 || true
  (cd "$SNOOK" && sh deploy/marquez/marquez.sh down >/dev/null 2>&1) || true
  # -v: a container started with `docker run` keeps its data in an anonymous
  # volume, and `rm -f` alone leaves that behind — which is how a purge once
  # kept Raaga's whole run history.
  docker rm -f -v raaga-pg keyring-keyvaultd tok-batch-fwd >/dev/null 2>&1 || true
  (cd "$KEYRING" && zsh deploy/testenv/down.sh >/dev/null 2>&1) || true
  (cd "$CUSTODY" && bash deploy/testenv/down.sh >/dev/null 2>&1) || true
  docker volume rm -f keyring-index >/dev/null 2>&1 || true
  $COMPOSE -f "$COMPOSE_SRC" down -v >/dev/null 2>&1 || true
  $COMPOSE -f "$COMPOSE_OBS" down -v >/dev/null 2>&1 || true
  docker volume prune -f >/dev/null 2>&1 || true
  # The Vault's store and its AppRole ids survive a purge: a purge is the
  # demo starting from nothing, and the credentials the runs read are not
  # the demo's — they were put there by hand, once, and are not typed again.
  if [ -d "$ST/vault" ]; then
    keep=$(mktemp -d); cp -R "$ST/vault" "$keep/vault"
    rm -rf "$ST"; mkdir -p "$ST"; cp -R "$keep/vault" "$ST/vault"; rm -rf "$keep"
    echo "purged: every container, volume and .state of the demo — the Vault's store kept"
  else
    rm -rf "$ST"
    echo "purged: every container, volume and .state of the demo"
  fi
}

case "${1:-}" in
  status) status; exit 0 ;;
  purge)  purge; exit 0 ;;
  # Named services only, nothing stopped: for runs whose sources are not the
  # phases' (scale-gcp/ brings its own Postgres profile in place of Oracle).
  up)     shift; for s in "$@"; do "up_$(echo "$s" | tr - _)"; echo "  up $s"; done; exit 0 ;;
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
for s in $want; do "up_$(echo "$s" | tr - _)"; echo "  up $s"; done
status
