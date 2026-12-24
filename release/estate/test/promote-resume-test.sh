#!/bin/sh
# estate.sh promote after one that stopped part-way. The vault's DSN files are
# the last thing a promote changes, so a primary they do not name is an
# unfinished failover: running promote again must finish it. It used to refuse
# ("neither side is a standby"), as rejoin did, and the vault stayed stopped;
# or, when the old side had already become a standby, it failed back to it.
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
# try <what> <vault side> <standby side> <dsn> <command> <expected actions, or refusal text>
try() {
	echo "$2" >"$T/state-vaulthost"; echo "$3" >"$T/state-sbhost"; echo "$4" >"$T/dsn"; : >"$T/log"
	out=$(FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" "$5" keyring 2>&1) || true
	got=$(grep -E '^(promote|rebuild|repoint|start)@' "$T/log" | tr '\n' ' ' | sed 's/ $//')
	case $6 in
		*@* ) [ "$got" = "$6" ] && { echo "ok   $1"; return; } ;;
		* ) [ -z "$got" ] && printf '%s' "$out" | grep -qF "$6" && { echo "ok   $1"; return; } ;;
	esac
	echo "FAIL $1: did '$got', want '$6'"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1))
}
over="promote@sbhost rebuild@vaulthost repoint@vaulthost"
back="promote@vaulthost rebuild@sbhost repoint@vaulthost"
try "a healthy pair fails over" primary standby localhost:5432 promote "$over"
try "a failed-over pair fails back" standby primary 10.0.0.12:5432 promote "$back"
try "a failover whose rebuild failed is finished" down primary localhost:5432 promote "$over"
try "a failover stopped after the rebuild is finished, not reversed" standby primary localhost:5432 promote "$over"
try "a failback whose rebuild failed is finished" primary down 10.0.0.12:5432 promote "$back"
try "a failback stopped after the rebuild is finished, not reversed" primary standby 10.0.0.12:5432 promote "$back"
try "a lost standby is rejoin's to rebuild" primary down localhost:5432 promote "run estate.sh rejoin keyring"
try "rejoin sends an unfinished failover to promote" down primary localhost:5432 rejoin "run estate.sh promote keyring again"
try "rejoin rebuilds a lost standby" primary down localhost:5432 rejoin "rebuild@sbhost start@vaulthost"
[ "$fails" = 0 ] || exit 1
