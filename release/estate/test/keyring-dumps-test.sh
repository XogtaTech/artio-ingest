#!/bin/sh
# The keyring's daily dumps, on the operator's side and on that of whoever can open them: what an
# inventory may say, and which dump counts. What the hosts do is in keyring-day-test.sh.
#
#   release/estate/test/keyring-dumps-test.sh
#
# Needs OpenSSL 3 (OPENSSL=<path> for another than the first one) and perl.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$HERE/cut.sh"
OPENSSL=${OPENSSL:-openssl}; export OPENSSL
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; cp "$HERE/../estate.sh" "$HERE/../lib.sh" "$T/"; cd "$T"
fails=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; tail -n 4 out | sed 's/^/     /'; fails=$((fails + 1)); }
"$OPENSSL" req -x509 -newkey rsa:3072 -nodes -days 9 -subj /CN=holder -keyout holder.key -out holder.pem 2>/dev/null
print() { "$OPENSSL" x509 -noout -fingerprint -sha256 -in "$1" | sed 's/.*=//'; }
cat >estate.inventory <<X
ESTATE_NAME=t
VERSION=1
ARCH=arm64
TRANSPORT=vlan
PRIVATE_CIDR=10.0.0.0/24
HOSTS="
kr  keyring 192.0.2.1 10.0.0.1
krs standby 192.0.2.2 10.0.0.2 STANDBY_OF=keyring
"
KEYRING_DUMPS_FOR=holder.pem
KEYRING_DUMPS_FINGERPRINT="$(print holder.pem)"
KEYRING_DUMPS_TO="
dumps@10.0.0.9 ssh-ed25519 AAAAC3Nz
dumps@backup.example:2222 ssh-ed25519 AAAAC3Nz
"
X
init() { INVENTORY=$1 sh estate.sh init >out 2>&1; }
init ./estate.inventory && [ "$(grep -c '^KEYRING_DUMPS_SECRET=[0-9a-f]\{64\}$' estate-state/secrets.env)" = 1 ] && ! grep -q "one target alone" out && ok "a first init with two targets" || bad "a first init"
! grep -q DUMPS_SECRET estate-state/kr/secrets.env && ok "  and no role is given the secret for what it does not do" || bad "the secret is in a host's secrets.env"
refuses() { # refuses <what> <words> <sed>
	sed "$3" estate.inventory >other; if cmp -s other estate.inventory; then bad "the test changed nothing: $1"; return; fi
	if init ./other; then bad "$1: it went through"; else grep -q "$2" out && ok "$1" || bad "$1"; fi
}
refuses "a target that is a host of the vault, by its private address" "is a host of a vault" 's/dumps@10.0.0.9/dumps@10.0.0.2/'
refuses "or by its public one" "is a host of a vault" 's/dumps@10.0.0.9/dumps@192.0.2.1/'
refuses "a target without its host key" "and its host key" 's/9 ssh-ed25519 AAAAC3Nz/9/'
refuses "something in it for a shell" "and its host key" 's/dumps@10.0.0.9/dumps@10.0.0.9;id/'
refuses "another fingerprint than the certificate's" "does not have the SHA-256 fingerprint" 's/^KEYRING_DUMPS_FINGERPRINT=.*/KEYRING_DUMPS_FINGERPRINT=00/'
refuses "a target and no certificate" "need KEYRING_DUMPS_FOR" '/^KEYRING_DUMPS_FOR/d'
refuses "a time that is none" "KEYRING_DAY is a time" 's/^VERSION=1/&\nKEYRING_DAY=25:00/;s/\\n/\
/'
sed '/^dumps@backup/d' estate.inventory >other; init ./other && grep -q "one target alone" out && ok "one target: a warning" || bad "one target"
echo "2026-01-01T00:00:00Z x keyring: a copy of its keys, keys.cms, for the certificate with the SHA-256 fingerprint $(print holder.pem | tr -d : | tr A-F a-f)" >>estate-state/fence-audit.log
init ./estate.inventory && grep -q "are encrypted for the same certificate" out && ok "the same certificate as for a copy of the KEKs: a warning" || bad "the same holder for both"
# A dump, made by hand as the vault's host makes it.
key=$(sed -n 's/^KEYRING_DUMPS_SECRET=//p' estate-state/secrets.env); mkdir d; word=0123456789abcdef0123456789abcdef
printf 'the first half, ' | "$OPENSSL" cms -encrypt -binary -aes-256-gcm -outform DER -out d/piece.0000 holder.pem; printf 'and the second' | "$OPENSSL" cms -encrypt -binary -aes-256-gcm -outform DER -out d/piece.0001 holder.pem
printf '%s' $word | "$OPENSSL" cms -encrypt -binary -aes-256-gcm -outform DER -out d/word holder.pem
sum() { "$OPENSSL" dgst -sha256 -r | cut -d' ' -f1; }
{ printf 'number 7\nvault v\nmade 1\ndate 1970-01-01T00:00:01Z\ncount erased|1\nproof %s\n' "$(printf '%s' $word | sum)"; for f in word piece.0000 piece.0001; do echo "$(sum <d/$f)  $f"; done; } >d/list
sign() { KD_KEY=$key perl -MDigest::SHA=hmac_sha256_hex -e 'local $/; print hmac_sha256_hex(<STDIN>, $ENV{KD_KEY})' <"$1/list" >"$1/sig"; }
sign d
dumps() { sh estate.sh keyring-dumps "$@" >out 2>&1; }
dumps check d && grep -q "dump 7 of this estate" out && ok "a dump of ours is known" || bad "a dump of ours"
dumps open d --key holder.key --to o && [ "$(cat o/keyring.dump)" = "the first half, and the second" ] && [ "$(cat o/keyring.counts)" = "erased|1" ] && grep -q "word $word" out && ok "  and opens, piece by piece, with its word" || bad "a dump that opens"
dumps open d --key holder.key --to o && bad "it writes over what was there" || ok "  and is not written over another"
mkdir -p noperl; printf '#!/bin/sh\necho "no Digest::SHA" >&2; exit 2\n' >noperl/perl; chmod +x noperl/perl
(PATH=$PWD/noperl:$PATH; dumps check d) && bad "a check that could not be made went through" || { grep -q "could not be checked" out && ! grep -q "is NOT a dump" out && ok "a check that cannot be made is no answer" || bad "a check without Digest::SHA"; }
cp -R d f; sed -i.b 's/erased|1/erased|0/' f/list; dumps check f && bad "a list that was changed counts" || { grep -q "is NOT a dump of this estate" out && ok "a list that was changed: not ours" || bad "a list that was changed"; }
cp -R d g; echo x >>g/piece.0001; dumps check g && bad "a piece that was changed counts" || ok "a piece that was changed: it does not count"
dumps open g --key holder.key && bad "it opens a piece that was changed" || ok "  nor open"
cp -R d h; printf 'count \033]0;x\007people|1\n' >>h/list; sign h; dumps open h --key holder.key && ! LC_ALL=C grep -q "$(printf '[\001-\010\013-\037]')" out && grep -q "people 1" out && ok "  what a list says goes to the terminal without control characters" || bad "control characters of a list"; rm -r h
# The list is what the dump is. Each of these is signed by us, or was one of ours.
odd() { # odd <what> <words> <commands in a copy of it>
	rm -rf h; cp -R d h; (cd h; eval "$3"); [ -z "${4:-}" ] || sign h
	dumps check h && { bad "$1: it counts"; return; }; grep -q "$2" out || { bad "$1: check"; return; }
	dumps open h --key holder.key --to h.o && { bad "$1: it opens"; return; }; grep -q "$2" out && [ ! -e h.o ] && ok "$1: it does not count, nor open" || bad "$1: open"
}
odd "a piece that the list does not name" "does not name: piece.0002" 'cp piece.0001 piece.0002'
odd "  piece.9999" "does not name: piece.9999" 'cp piece.0001 piece.9999'
odd "  any other file" "does not name: .notes" 'echo x >.notes'
odd "a piece that is not there" "piece.0001 is not in h" 'rm piece.0001'
odd "a link in the place of a piece" "piece.0001 is not in h, or is no file" 'mv piece.0001 ../moved; ln -s ../moved piece.0001'
odd "a list with the pieces in another order" "names piece.0001 where its first piece" '{ grep -v piece list; grep piece.0001 list; grep piece.0000 list; } >l; mv l list' sign
odd "a list with a piece twice" "names piece.0001 where its piece 2" 'grep piece.0001 list >l; cat l >>list; rm l' sign
odd "a list with a hole" "names piece.0002 where its piece 1" 'mv piece.0001 piece.0002; sed s/piece.0001/piece.0002/ list >l; mv l list' sign
odd "a list without the word" "has no list of pieces" 'grep -v "  word" list >l; mv l list' sign
"$OPENSSL" req -x509 -newkey rsa:3072 -nodes -days 9 -subj /CN=other -keyout other.key -out other.pem 2>/dev/null
dumps open d --key other.key && bad "another key opens it" || ok "another's key opens nothing"
dumps target && sh -n out && grep -q '^KEEP=30$' out && ok "the target's program is whole" || bad "the target's program"
# What goes into the one line that a vault's host runs as root: a name can be from a table or a directory.
(
	# shellcheck disable=SC2034 # read by the piece of estate.sh
	RELEASE_LIB=: PROMOTE_SCRIPT='echo "=$V"' SSH_USER=root; warn() { echo "$*"; }
	eval "$(cut_out estate.sh '^promote_on() {')"; ssh() { shift 5; sh -c "$*"; }
	said() { promote_on h ACT=x V="$1" 2>&1; }
	[ "$(said "/srv/a.b:1")/$(said "'two words'")/$(said "''")" = "=/srv/a.b:1/=two words/=" ] || exit 1
	for v in "x\$(touch ran)" "'a'\$(touch ran)'b'" 'x;touch ran' 'x`touch ran`' 'x>ran' 'a b' "'"; do said "$v" | grep -q "^nothing was run on h" || exit 1; done
	[ ! -e ran ]
) >out 2>&1 && ok "a value with a command in it runs nothing on a vault's host" || bad "a value with a command in it"
[ "$fails" = 0 ]
