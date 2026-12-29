#!/usr/bin/env bash
#
# Bring Marquez up with plain docker — no Compose required.
#
#   ./deploy/marquez/marquez.sh up
#   ./deploy/marquez/replay.sh deploy/marquez/example-bundle.json
#   ./deploy/marquez/marquez.sh status
#   ./deploy/marquez/marquez.sh down
#
# The compose file next door is kept for environments that have the plugin, but
# this is the path that was actually exercised: the Compose plugin is not
# installed on the development machine, and the vault repository already builds
# its Postgres and DR topologies with plain docker for the same reason.
#
# The Marquez images are linux/amd64 only. For a Docker engine of another kind,
# as on a Mac with Apple silicon, native.Dockerfile puts the programs in
# them on a Java and a Node of that kind, so no emulation is needed.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NET=artio-marquez
DB=artio-marquez-db
API=artio-marquez-api
WEB=artio-marquez-web
VERSION="${MARQUEZ_VERSION:-0.51.1}"
API_PORT="${MARQUEZ_API_PORT:-5051}"   # 5000 collides with AirPlay Receiver on macOS
ADMIN_PORT="${MARQUEZ_ADMIN_PORT:-5052}"
WEB_PORT="${MARQUEZ_WEB_PORT:-3000}"
WEB_BIND="${MARQUEZ_WEB_BIND:-127.0.0.1}"   # where the web UI listens; loopback unless told

# wait_for <what> <seconds> <container> <command...>: until the command succeeds,
# and no longer than that; stop at once if the container has exited (an image
# this machine cannot run exits at start, and waiting on it would be for ever).
wait_for() {
  what=$1; limit=$2; c=$3; shift 3
  printf 'waiting for %s' "$what"; t=0
  until "$@" >/dev/null 2>&1; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" != true ]; then
      echo; echo "marquez.sh: $c is not running:" >&2; docker logs --tail 5 "$c" >&2 2>&1
      return 1
    fi
    [ "$t" -ge "$limit" ] && { echo; echo "marquez.sh: $what not ready after ${limit}s" >&2; return 1; }
    printf .; sleep 3; t=$((t + 3))
  done
  echo ' ready'
}

# images: the two images for this engine, into API_IMAGE and WEB_IMAGE.
images() {
  API_IMAGE=marquezproject/marquez:$VERSION WEB_IMAGE=marquezproject/marquez-web:$VERSION
  arch=$(docker version -f '{{.Server.Arch}}')
  [ "$arch" != amd64 ] || return 0
  echo "Marquez is published for x86-64 only: putting its programs on $arch"
  for part in api web; do
    docker image inspect "artio-marquez-$part:$VERSION-$arch" >/dev/null 2>&1 ||
      docker build -q --build-arg "VERSION=$VERSION" --target "$part" -t "artio-marquez-$part:$VERSION-$arch" - < "$HERE/native.Dockerfile" >/dev/null
  done
  API_IMAGE=artio-marquez-api:$VERSION-$arch WEB_IMAGE=artio-marquez-web:$VERSION-$arch
}

up() {
  images
  down >/dev/null 2>&1 || true
  docker network create "$NET" >/dev/null

  docker run -d --name "$DB" --network "$NET" \
    -e POSTGRES_USER=marquez -e POSTGRES_PASSWORD=marquez -e POSTGRES_DB=marquez \
    postgres:16-alpine >/dev/null
  wait_for postgres 120 "$DB" docker exec "$DB" pg_isready -h 127.0.0.1 -U marquez -q

  docker run -d --name "$API" --network "$NET" \
    -e MARQUEZ_PORT=5000 -e MARQUEZ_ADMIN_PORT=5001 \
    -e POSTGRES_HOST="$DB" -e POSTGRES_PORT=5432 \
    -e POSTGRES_DB=marquez -e POSTGRES_USER=marquez -e POSTGRES_PASSWORD=marquez \
    -p "127.0.0.1:${API_PORT}:5000" -p "127.0.0.1:${ADMIN_PORT}:5001" \
    "$API_IMAGE" >/dev/null
  wait_for "marquez api" 900 "$API" curl -sf "http://localhost:${ADMIN_PORT}/healthcheck"

  docker run -d --name "$WEB" --network "$NET" \
    -e MARQUEZ_HOST="$API" -e MARQUEZ_PORT=5000 -e WEB_PORT=3000 \
    -p "${WEB_BIND}:${WEB_PORT}:3000" "$WEB_IMAGE" >/dev/null
  wait_for web 600 "$WEB" curl -sf -o /dev/null "http://localhost:${WEB_PORT}"

  echo
  echo "api  http://localhost:${API_PORT}"
  echo "ui   http://localhost:${WEB_PORT}"
}

status() {
  docker ps --filter "name=artio-marquez" --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'
}

down() {
  docker rm -f -v "$WEB" "$API" "$DB" >/dev/null 2>&1 || true
  docker network rm "$NET" >/dev/null 2>&1 || true
  echo "marquez torn down"
}

case "${1:-up}" in
  up)     up ;;
  down)   down ;;
  status) status ;;
  *)      echo "usage: $0 [up|down|status]" >&2; exit 2 ;;
esac
