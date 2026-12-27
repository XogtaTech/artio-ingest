#!/bin/sh
# The versions of k_index and the DEK that custody's units name: hmacsvc without one serves
# the newest in Vault, and a restart in a rotation would give known cards a second token.
#
#   release/estate/test/custody-key-versions-test.sh
#
# Needs sh and jq. The part of the role that decides is run with a stand-in for Vault, the
# journal and the units.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$HERE/cut.sh"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/units"
{ cut_out "$HERE/../roles/custody/setup.sh" '^vault_says() {'; cut_out "$HERE/../roles/custody/setup.sh" '^unit_flag() {' '^say "keys in use'; } | sed "s#/etc/systemd/system#$T/units#" >"$T/part"
[ "$(wc -l <"$T/part")" -gt 10 ] || { echo "FAIL the part that decides is gone"; exit 1; }
printf '#!/bin/sh\nfor a in "$@"; do last=$a; done\nprintf %s "{\\"data\\":{\\"current_version\\":$(cat "%s/$(basename "$last")"),\\"versions\\":$(cat "%s/versions")}}"\n' "'%s'" "$T" "$T" | sed "s/printf '%s' /printf '%s' /" >"$T/bin/vault"
printf '#!/bin/sh\ncat "%s/journal" 2>/dev/null\n' "$T" >"$T/bin/journalctl"
chmod +x "$T/bin/"*
v() { printf '"%s":{"deletion_time":"%s","destroyed":%s}' "$1" "${3:-}" "${2:-false}"; }
echo "{$(v 1),$(v 2)}" >"$T/versions"
fails=0
# try <what> <k_index versions> <DEK versions> <want, or what the refusal says>
try() {
	echo "$2" >"$T/k_index"; echo "$3" >"$T/dek"
	got=$(PATH="$T/bin:$PATH" K_INDEX_VERSION="${GIVEN:-}" KMS_STATE="$T/custody-kms.env" sh -euc 'say() { :; }; set_versions() { sort -n "$(dirname "$KMS_STATE")/set-$1"; }; fail() { echo "refused: $*"; exit 0; }; . "$1"; echo "$hmac_args|$vault_args|$tokenize_args"' sh "$T/part" 2>&1)
	case $got in *"$4"* ) echo "ok   $1" ;; * ) echo "FAIL $1: got '$got', want '$4'"; fails=$((fails + 1)) ;; esac
}
try "a first install names version 1" 1 1 " -key-version 1||"
try "a rotation that was begun, and no log of the service" 2 1 "refused: Vault has more than one version"
echo '{"msg":"hmac service listening","k_index_versions":[1],"primary_version":1,"key_locked":true}' >"$T/journal"
try "with its log, the one it serves and not the newest" 2 1 " -key-version 1||"
echo 'level=INFO msg="hmac service listening" primary_version=2 key_locked=true' >>"$T/journal"
try "a log that names two says nothing" 2 1 "refused: Vault has more than one version"
GIVEN=2; try "then the operator says it" 2 1 " -key-version 2||"; GIVEN=""
printf 'ExecStart=/x/tok-hmacsvc -socket /run/s -key-version 1 -dual-write-versions 2 \\\n' >"$T/units/xogta-tok-hmacsvc.service"
printf 'ExecStart=/x/tok-tokenize -partitions 64 -dual-write-table pan_index_v2 -dual-write-key-version 2 \\\n' >"$T/units/xogta-tok-tokenize.service"
try "an install in a rotation keeps what the units say" 2 1 " -key-version 1 -dual-write-versions 2|| -dual-write-table pan_index_v2 -dual-write-key-version 2"
GIVEN=2; try "an old line in the inventory does not undo what a unit says" 2 1 "refused: xogta-tok-hmacsvc runs with -key-version 1"
GIVEN=1; try "and one that agrees is no matter" 2 1 " -key-version 1 -dual-write-versions 2||"; GIVEN=""
try "a second DEK: the cards under the first are opened too" 1 2 "| -dek-versions 1,2|"
echo "{$(v 1),$(v 2 true),$(v 3)}" >"$T/versions"; try "a third, and the second was destroyed" 1 3 "| -dek-versions 1,3|"
echo "{$(v 1),$(v 2 false 2026-12-01T00:00:00Z),$(v 10)}" >"$T/versions"; try "and one that was deleted" 1 10 "| -dek-versions 1,10|"
printf 'ExecStart=/x/tok-vaultsvc -principals p -dek-versions 2 \\\n' >"$T/units/xogta-tok-vaultsvc.service"
try "and one that was retired stays out" 1 2 "| -dek-versions 2|"
# In a KMS the versions are those of the key set, and which DEK new cards get is in custody-kms.env.
touch "$T/custody-kms.env"; echo 1 >"$T/set-k_index"; printf '1\n2\n' >"$T/set-dek"
printf 'ExecStart=/x/tok-vaultsvc -principals p -dek-versions 1,2 -current-dek 1 \\\n' >"$T/units/xogta-tok-vaultsvc.service"
rm "$T/units/xogta-tok-hmacsvc.service" "$T/units/xogta-tok-tokenize.service" "$T/journal"
try "on a key set the unit names no DEK" 9 9 " -key-version 1||"
[ "$fails" = 0 ] || exit 1
