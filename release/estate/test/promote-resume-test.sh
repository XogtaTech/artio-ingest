#!/bin/sh
# estate.sh promote after one that stopped part-way. What a promote is making the
# primary is written on the vault host before it is, and removed once the services
# are confirmed on it: running promote again finishes that, and never reverses it.
# Nothing is concluded from the DSN files. A pair that does not agree with them,
# with no such record, is refused until the operator says which side it is to be.
#
#   release/estate/test/promote-resume-test.sh
#
# Needs sh and awk. ssh is a stand-in that answers for the two hosts and
# records what each was asked to do; nothing else is contacted.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/state"
cat >"$T/bin/ssh" <<'SSH'
#!/bin/sh
cat >/dev/null
for a in "$@"; do last=$a; case $a in root@*) host=${a#root@} ;; esac; done
act=$(printf '%s\n' "$last" | sed -n 's/^env ACT=\([a-z]*\).*/\1/p')
case $act in
	state ) cat "$FAKE/state-$host" ;;
	dsn ) cat "$FAKE/dsn" ;;
	record ) cat "$FAKE/record" ;;
	repoint ) echo "$act@$host" >>"$FAKE/log"; exit "$(cat "$FAKE/rc-repoint")" ;;
	attached ) exit "$(cat "$FAKE/rc-attached")" ;;
	* ) echo "$act@$host" >>"$FAKE/log" ;;
esac
SSH
chmod +x "$T/bin/ssh"
cat >"$T/inventory" <<'INV'
ESTATE_NAME=t
VERSION=1
SSH_USER=root
HOSTS="
kr   keyring  vaulthost  10.0.0.11
krsb standby  sbhost     10.0.0.12  STANDBY_OF=keyring
"
INV
fails=0
echo 0 >"$T/rc-repoint"; echo 1 >"$T/rc-attached"
# try <what> <vault side> <standby side> <dsn> <recorded> <command> <expected actions, or refusal text> [<flag>]
try() {
	echo "$2" >"$T/state-vaulthost"; echo "$3" >"$T/state-sbhost"; echo "$4" >"$T/dsn"; : >"$T/log"; : >"$T/record"
	[ "$5" = - ] || echo "$5" >"$T/record"
	# shellcheck disable=SC2086 # ${8:-} is one flag or none
	out=$(FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" "$6" keyring ${8:-} 2>&1) || true
	set -- "$1" "$2" "$3" "$4" "$6" "$7"
	got=$(grep -E '^(begin|promote|rebuild|repoint|finish|start)@' "$T/log" | tr '\n' ' ' | sed 's/ $//')
	case $6 in
		*@* ) [ "$got" = "$6" ] && { echo "ok   $1"; return; } ;;
		* ) [ -z "$got" ] && printf '%s' "$out" | grep -qF "$6" && { echo "ok   $1"; return; } ;;
	esac
	echo "FAIL $1: did '$got', want '$6'"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1))
}
over="begin@vaulthost promote@sbhost rebuild@vaulthost repoint@vaulthost finish@vaulthost"
back="begin@vaulthost promote@vaulthost rebuild@sbhost repoint@vaulthost finish@vaulthost"
A=localhost:5432 B=10.0.0.12:5432
try "a healthy pair fails over" primary standby $A - promote "$over"
try "a failed-over pair fails back" standby primary $B - promote "$back"
try "a crashed primary fails over" down standby $A - promote "$over"
try "a failover whose rebuild failed is finished" down primary $A keyring_standby promote "$over"
try "a failover stopped after the rebuild is finished, not reversed" standby primary $A keyring_standby promote "$over"
try "a failover stopped after the DSN was written is finished, not reversed" standby primary $B keyring_standby promote "$over"
try "a failback whose rebuild failed is finished" primary down $B keyring promote "$back"
try "a failback stopped after the DSN was written is finished, not reversed" primary standby $A keyring promote "$back"
echo 0 >"$T/rc-attached"
try "a standby that follows already is not rebuilt" standby primary $B keyring_standby promote \
	"begin@vaulthost promote@sbhost repoint@vaulthost finish@vaulthost"
echo 1 >"$T/rc-attached" ; echo 1 >"$T/rc-repoint"
try "services that did not follow leave it unfinished" primary standby $A - promote \
	"begin@vaulthost promote@sbhost rebuild@vaulthost repoint@vaulthost"
echo 0 >"$T/rc-repoint"
try "a DSN that names no primary, and no record, is not guessed at" standby primary $A - promote "no unfinished promote is recorded"
try "nor the other way round" primary standby $B - promote "no unfinished promote is recorded"
try "the operator says which" standby primary $A - promote "$over" --to=keyring_standby
try "a side that is not one" primary standby $A - promote "keyring: --to is keyring" --to=kr
try "--to does not reverse an unfinished one" standby primary $A keyring_standby promote "did not finish" --to=keyring
try "a lost standby is rejoin's to rebuild" primary down $A - promote "run estate.sh rejoin keyring"
try "rejoin sends an unfinished failover to promote" standby primary $B keyring_standby rejoin "run estate.sh promote keyring again"
try "rejoin rebuilds a lost standby" primary down $A - rejoin "rebuild@sbhost start@vaulthost"
[ "$fails" = 0 ] || exit 1
