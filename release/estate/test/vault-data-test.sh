#!/bin/sh
# An install does not put a vault's data at risk: not the database that a failover
# made the primary, not the standby of a vault host that was replaced by an empty
# one, and not rows by making new keys beside them.
#
#   release/estate/test/vault-data-test.sh [<release/estate of another version>]
#
# Needs Docker. In one container with real Postgres and a real HashiCorp Vault, the
# two hosts of the keyring are two addresses, each with its cluster. estate.sh and
# lib.sh are the real ones, and so are the parts of the roles that make clusters and
# keys, cut out of their setup.sh. ssh runs its command here, install.sh runs those
# parts, and systemctl and curl are stand-ins.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
box=$(docker run -d --init --shm-size=1g ubuntu:24.04 sleep 3600)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
free=$(docker exec "$box" df -Pk / | awk 'NR == 2 { print int($4 / 1048576) }')
[ "$free" -ge 4 ] || { echo "Docker has $free GB free; this needs 4"; exit 1; }
docker cp -q "${1:-$HERE/..}" "$box:/estate"
docker cp -q "$HERE" "$box:/test"
docker cp -q "$HERE/../../../docs/ESTATE.md" "$box:/ESTATE.md"
# The binary alone; the image is the one the vaults' own tests use.
v=$(docker create hashicorp/vault@sha256:dfa48c2fa2b0099ccb47681ec5c4804bf5aec9d6879ecfee07ad4b92a5427ad6)
docker cp -q "$v:/bin/vault" - | docker exec -i "$box" tar -xf - -C /usr/local/bin
docker rm -v "$v" >/dev/null
docker exec "$box" sh /test/vault-data-box.sh
