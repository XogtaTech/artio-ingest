#!/bin/sh
# Every state of a vault's two sides in pair-states.txt, made with real Postgres clusters,
# and in each of them install, promote and rejoin: what the table says they do, that a
# refusal changes nothing, and that what they print is run to its end.
#
#   release/estate/test/pair-states-test.sh [<state>...]
#   PART=1/4 release/estate/test/pair-states-test.sh      a quarter of them, for CI
#
# Needs Docker. It works in the box of vault-data-test.sh.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${PART:-}" ]; then
	# shellcheck disable=SC2046 # one name to a word
	set -- $(grep -v '^#' "$HERE/pair-states.txt" | cut -d'|' -f1 | awk -v k="${PART%/*}" -v n="${PART#*/}" 'NR % n == k % n')
fi
box=$(docker run -d --init --shm-size=1g ubuntu:24.04 sleep 7200)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
free=$(docker exec "$box" df -Pk / | awk 'NR == 2 { print int($4 / 1048576) }')
[ "$free" -ge 4 ] || { echo "Docker has $free GB free; this needs 4"; exit 1; }
docker cp -q "$HERE/.." "$box:/estate"
docker cp -q "$HERE" "$box:/test"
docker exec -e ONLY_STATES="$*" "$box" sh /test/pair-states-box.sh
