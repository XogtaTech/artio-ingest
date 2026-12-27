#!/bin/sh
# An install does not put a vault's data at risk: not the database that a failover
# made the primary, not the standby of a vault host that was replaced by an empty
# one, and not rows by making new keys beside them.
#
#   [PART=<part>] release/estate/test/vault-data-test.sh [<release/estate of another version>]
#
# All of it takes an hour and a half. vault-data-parts.txt has it in parts, which CI runs side by side.
# Needs Docker. In one container with real Postgres and a real HashiCorp Vault, the
# two hosts of the keyring are two addresses, each with its cluster. estate.sh and
# lib.sh are the real ones, and so are the parts of the roles that make clusters and
# keys, cut out of their setup.sh. ssh runs its command here, install.sh runs those
# parts, and systemctl and curl are stand-ins.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# Every section is in one part, and every part is a job, or nothing runs.
parts=$(grep -v '^#' "$HERE/vault-data-parts.txt"); 
# A section is a line that begins with a clean /tmp, or says that it goes on from the one before, and then stands behind that in the same part.
titles() { sed -n -e 's/^clean_tmp; echo "-- \(.*\)"$/\1/p' -e 's/^echo "-- \(.*\)" # goes on from the one before$/\1/p' "$HERE/vault-data-box.sh"; }
[ "$(titles | wc -l)" -eq "$(grep -c '^[^#]*echo "-- ' "$HERE/vault-data-box.sh")" ] || { echo "a section of vault-data-box.sh begins neither with a clean /tmp nor with what it goes on from"; exit 1; }
all=$(titles | sort)
[ "$(printf '%s\n' "$parts" | sed 's/^[a-z-]* | //' | sort)" = "$all" ] || { echo "vault-data-parts.txt has not each section of vault-data-box.sh once"; exit 1; }
if [ "${GITHUB_ACTIONS:-}" = true ]; then
	jobs=$(sed -n 's/^ *part: \[\(.*\)\] # vault-data-parts.txt$/\1/p' "$HERE/../../../.github/workflows/ci.yml" | tr -d ' ' | tr ',' '\n' | sort)
	[ "$jobs" = "$(printf '%s\n' "$parts" | cut -d' ' -f1 | sort -u)" ] || { echo "the jobs in ci.yml are not the parts of vault-data-parts.txt"; exit 1; }
fi
[ -z "${PART:-}" ] || printf '%s\n' "$parts" | grep -q "^$PART | " || { echo "no part $PART in vault-data-parts.txt"; exit 1; }
box=$(docker run -d --init --shm-size=1g ubuntu:24.04 sleep 7200)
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
# What stands before the first section and after the last is in each part.
docker exec "$box" awk -v part="${PART:-}" '
	NR == FNR { if ($0 !~ /^#/) { p = $1; sub(/^[a-z-]* \| /, ""); of[$0] = p }; next }
	/^(clean_tmp; )?echo "-- / {
		t = $0; sub(/^(clean_tmp; )?echo "-- /, "", t); sub(/"( # goes on .*)?$/, "", t)
		if ($0 ~ /# goes on/ && of[t] != of[was]) { print "echo \"FAIL a section goes on from one of another part: " t "\"; exit 1"; exit }
		skip = part != "" && of[t] != part; was = t
	}
	/^# -- the end$/ { skip = 0 }
	!skip' /test/vault-data-parts.txt /test/vault-data-box.sh | docker exec -i "$box" sh -c 'cat >/vault-data.sh'
docker exec "$box" sh /vault-data.sh
