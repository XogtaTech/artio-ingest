#!/bin/sh
# The version of the KEK that the keyring's unit names. An install wrote 1 there, whatever it
# was: after a rotation the vault then opened nobody, and wrapped new people under a number
# that is another key's.
#
#   release/estate/test/keyring-kek-version-test.sh
#
# Needs sh. The part of the role that decides is run with units of its own.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
R="$HERE/../roles/keyring/setup.sh" U=$T/system/xogta-artio-keyringd.service
mkdir -p "$T/system"
{ sed -n '/^kek_of_unit() {/,/^}/p' "$R"; sed -n '/^kek_version=/,/^say "the KEK in use/p' "$R"; } | sed -e "s#/etc/systemd/system#$T/system#g" -e "s#/etc/xogta/opening-keyring#$T/opening#" >"$T/part"
[ "$(wc -l <"$T/part")" -gt 10 ] || { echo "FAIL the part that decides is gone"; exit 1; }
mkdir "$T/bin"; printf '#!/bin/sh\ncase "$*" in *to_regclass* ) cat "%s/there" ;; *dek_version* ) cat "%s/max" ;; esac\n' "$T" "$T" >"$T/bin/su"; chmod +x "$T/bin/su"
echo f >"$T/there"; echo 0 >"$T/max"; PATH=$T/bin:$PATH; export PATH
fails=0
# try <what> <what is made here: yes or no> <want, or what the refusal says>
try() {
	got=$(KEK_VERSION="${GIVEN:-}" keks_made=$2 sh -euc 'say() { :; }; fail() { echo "refused: $*"; exit 0; }; . "$1"; echo "version $kek_version"' sh "$T/part" 2>&1)
	if printf '%s\n' "$got" | grep -q -- "$3"; then echo "ok   $1"; else echo "FAIL $1: got '$got', want '$3'"; fails=$((fails + 1)); fi
}
try "a first install names version 1" yes "version 1"
: >"$T/opening"; try "and one that was cut before the vault opened" no "version 1"; rm "$T/opening"
try "a KEK that is there and no unit: it asks" no "refused: this host has a KEK, and no unit that says which version"
GIVEN=2; try "  and takes the answer" no "version 2"; GIVEN=x; try "  if it is a number" no "refused: KEK_VERSION is the number"; GIVEN=""
printf 'ExecStart=/x/artio-keyringd \\\n  -addr a:1 \\\n  -kek-version 1 -require-secret-files -reveal-policy p\n' >"$U"; try "a unit that says 1" no "version 1"
sed -i.bak 's/-kek-version 1/-kek-version 3/' "$U"; try "after two rotations the 3 stays" no "version 3"
GIVEN=1; try "an old line in the inventory does not undo what the unit says" no "refused: xogta-artio-keyringd runs with -kek-version 3"; GIVEN=3; try "and one that agrees is no matter" no "version 3"; GIVEN=""
mkdir "$U.d"; printf '[Service]\nExecStart=\nExecStart=/x/artio-keyringd -kek-version=4 -require-secret-files\n' >"$U.d/override.conf"; try "a drop-in of the operator's counts" no "version 4"
rm -r "$U.d"; echo t >"$T/there"; echo 3 >"$T/max"; try "rows under the version that the unit names" no "version 3"
echo 2 >"$T/max"; try "and under an older one, in the middle of a rotation" no "version 3"
sed -i.bak 's/-kek-version 3/-kek-version 1/' "$U"; echo 2 >"$T/max"; try "a unit that an install of 1.0.0.103 wrote after a rotation: refused, and where to read on" no "refused: this vault has keys under version 2 of the KEK, and its unit names version 1. .*A vault whose keys were rotated"
rm "$U"; GIVEN=1; try "a number given that is too small" no "refused: this vault has keys under version 2"; GIVEN=""; try "no number, over a vault with rows: it asks and does not take 1" no "refused: this host has a KEK, and no unit"
: >"$T/there"; GIVEN=2; try "a database that does not answer" no "refused: the database did not say"; GIVEN=""
if grep -n -- '-kek-version [0-9]' "$R"; then echo "FAIL the role writes a number of its own"; fails=$((fails + 1)); else echo "ok   the role writes no number of its own"; fi
grep -qF -- '-require-secret-files -kek-version "$kek_version"' "$R" && grep -qF -- '-kek-version $kek_version -require-secret-files' "$R" && echo "ok   and names it in the unit and when it asks the program" || { echo "FAIL it is not named where the program runs"; fails=$((fails + 1)); }
[ "$fails" = 0 ] || exit 1
