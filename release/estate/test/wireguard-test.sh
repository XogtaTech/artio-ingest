#!/bin/sh
# wg_configure (lib.sh) writes a private key, so its file is 0600, and it must
# leave the installer's umask as it found it: a 077 that outlived it made
# /srv/target root-only, and the object store of every estate with
# TRANSPORT=wireguard could not open its own data directory. And run again on
# a host whose tunnel is up, it applies the peers it wrote: it used to leave
# the tunnel as it was, so a machine added to an estate reached no one.
#
#   release/estate/test/wireguard-test.sh
#
# Needs sh and an ls that prints modes. Starts nothing.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck disable=SC1091 # lib.sh is found at run time from this script's directory; CI lints without -x
. "$HERE/../lib.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
UP=no
systemctl() { if [ "$1" = is-active ]; then [ "$UP" = yes ]; else CALLS="$CALLS $1"; fi; }
wg() { CALLS="$CALLS wg-$1"; cp "$3" "$T/applied"; }
CALLS=""
ip() { :; }
mode() { ls -ld "$1" | cut -c1-10; }

fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $2, want $3"; fails=$((fails + 1)); fi; }

umask 022
echo key >"$T/wg.key"
printf 'PEER 10.77.0.12/32 192.0.2.1:51820\n' >"$T/wg.peers"
WG_DIR=$T/wireguard wg_configure wg0 10.77.0.11/24 51820 "$T/wg.key" "$T/wg.peers"
mkdir "$T/after"
check "the tunnel's configuration is owner-only" "$(mode "$T/wireguard/wg0.conf")" "-rw-------"
check "a directory made after it is not" "$(mode "$T/after")" "drwxr-xr-x"
check "the peer is in it" "$(grep -c '^Endpoint = 192.0.2.1:51820$' "$T/wireguard/wg0.conf")" 1
check "a tunnel that is down is started" "$CALLS" " enable"

# A host added to an estate that is running.
UP=yes CALLS=""
printf '#!/bin/sh\ncat "$2"\n' >"$T/wg-quick"; chmod +x "$T/wg-quick"; PATH=$T:$PATH
printf 'PEER2 10.77.0.16/32 192.0.2.2:51820\n' >>"$T/wg.peers"
WG_DIR=$T/wireguard wg_configure wg0 10.77.0.11/24 51820 "$T/wg.key" "$T/wg.peers"
check "a tunnel that is up takes the new peers without a restart" "$CALLS" " wg-syncconf enable"
check "both peers are applied" "$(grep -c '^\[Peer\]' "$T/applied")" 2
check "the copy that held the key is gone" "$(ls "$T/wireguard")" wg0.conf
[ "$fails" = 0 ] || exit 1
