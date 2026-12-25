#!/bin/sh
# Every state of a vault's two sides in pair-states.txt, made with real Postgres clusters,
# and in each of them install, promote and rejoin: what the table says they do, that a
# refusal changes nothing, and that what they print is run to its end.
#
#   release/estate/test/pair-states-test.sh [<state>...]
#
# Needs Docker. It works in the box of vault-data-test.sh.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
box=$(docker run -d --init ubuntu:24.04 sleep 7200)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
docker cp -q "$HERE/.." "$box:/estate"
docker cp -q "$HERE" "$box:/test"
docker exec -e ONLY_STATES="$*" "$box" sh /test/pair-states-box.sh
