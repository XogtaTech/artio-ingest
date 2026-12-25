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
box="" image=""
trap '[ -z "$box" ] || docker rm -f -v "$box" >/dev/null; [ -z "$image" ] || docker rmi -f "$image" >/dev/null' EXIT
if [ -z "${SYSTEMD:-}" ]; then box=$(docker run -d --init --shm-size=1g ubuntu:24.04 sleep 7200); else
	# SYSTEMD=yes: with systemd as its first process, which starts and stops Postgres as it
	# does on a host: pg_ctlcluster hands over to it.
	base=$(docker run -d ubuntu:24.04 sleep 600)
	docker exec "$base" sh -c 'apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends systemd systemd-sysv dbus' >/dev/null 2>&1
	image=$(docker commit "$base"); docker rm -f -v "$base" >/dev/null
	box=$(docker run -d --privileged --cgroupns=private --shm-size=1g --tmpfs /run --tmpfs /run/lock -e container=docker "$image" /sbin/init)
	for _ in $(seq 1 60); do docker exec "$box" systemctl is-system-running 2>/dev/null | grep -q "running\|degraded" && break; sleep 1; done
fi
free=$(docker exec "$box" df -Pk / | awk 'NR == 2 { print int($4 / 1048576) }')
[ "$free" -ge 4 ] || { echo "Docker has $free GB free; this needs 4"; exit 1; }
docker cp -q "$HERE/.." "$box:/estate"
docker cp -q "$HERE" "$box:/test"
docker exec -e ONLY_STATES="$*" -e BWK_AWK="${BWK_AWK:-}" -e BIG_MB="${BIG_MB:-3000}" "$box" sh "/test/${BOX:-pair-states-box.sh}"
