#!/bin/sh
# estate.sh key-custody: what it refuses, and that the identities it lends for a
# move are taken back however the move ends. The keys themselves are moved in
# key-custody-estate.sh, on real hosts.
#
#   release/estate/test/key-custody-test.sh
#
# Needs sh and awk. ssh is a stand-in that answers for the two hosts and
# records what each was asked to do; nothing else is contacted.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
T=$(mktemp -d); trap 'rm -r "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/state" "$T/kms/custodian" "$T/kms/keyring"
echo A=1 >"$T/kms/custodian/kms.env"; echo A=1 >"$T/kms/keyring/kms.env"
cat >"$T/bin/ssh" <<'SSH'
#!/bin/sh
cat >/dev/null
for a in "$@"; do last=$a; case $a in root@*) host=${a#root@} ;; esac; done
act=$(printf '%s\n' "$last" | sed -n 's/^env .*ACT=\([a-z]*\).*/\1/p')
case $act in
	facts ) # as pg_facts says it, of a pair in order
		is=$(cat "$FAKE/state-$host"); up=yes; [ "$is" != down ] || { is=standby up=no; }
		printf 'kind=%s\nup=%s\nsys=1\nseg=16777216\ntl=1\nend=0/3000100\ndid=0/3000100\nhist=\nlast=now\nlog=ok\nstartable=yes\nfollows=streaming\n' "$is" "$up"
		[ "$host" != vaulthost ] || echo dsn=localhost:5432
		exit ;;
	sums ) printf '2 aa\n3 bb\nmark\n'; exit ;;
	tail ) echo commits=0; exit ;;
	fingerprint ) cat "$FAKE/rows-$host"; exit ;;
esac
case $last in
	*"key-custody.sh id" ) cat "$FAKE/vault-id"; exit ;;
	*"key-custody.sh copy" ) echo "copy@$host" >>"$FAKE/log"; [ -d "$FAKE/host" ] && tar -C "$FAKE/host" -cf - etc; exit ;;
	*"key-custody.sh move" ) echo "move@$host" >>"$FAKE/log"; [ ! -e "$FAKE/slow" ] || { : >"$FAKE/moving"; sleep 5; }; exit "$(cat "$FAKE/rc-move")" ;;
	*key-custody.sh* ) c=${last##*key-custody.sh }; echo "$c@$host" >>"$FAKE/log"; exit "$(cat "$FAKE/rc-$c" 2>/dev/null || echo 0)" ;;
	*"mkdir -p"*kms-custodian* ) echo "lend@$host" >>"$FAKE/log"; exit "$(cat "$FAKE/rc-lend" 2>/dev/null || echo 0)" ;;
	*"rm -rf /run/xogta/kms-custodian"* ) echo "takeback@$host" >>"$FAKE/log" ;;
esac
SSH
chmod +x "$T/bin/ssh"
mkdir -p "$T/host/etc/xogta/keyring/kms"
echo state >"$T/host/etc/xogta/keyring-kms.env"; echo wrapped >"$T/host/etc/xogta/keyring/kms/kek"
echo vault-one >"$T/vault-id"
# What the vault host's own key-custody.sh would answer to "digest".
# shellcheck disable=SC1091 # lib.sh is beside the roles
digest=$(. "$HERE/../lib.sh" >/dev/null 2>&1; files_digest "$T/host" "etc/xogta/keyring-kms.env etc/xogta/keyring/kms")
inventory() { # inventory [<line>...]
	{
		printf 'ESTATE_NAME=t\nVERSION=1\nSSH_USER=root\nKMS_DIR=%s/kms\n' "$T"
		[ $# = 0 ] || printf '%s\n' "$@"
		printf 'HOSTS="\nkr   keyring  vaulthost  10.0.0.11\nkrsb standby  sbhost     10.0.0.12  STANDBY_OF=keyring\n"\n'
	} >"$T/inventory"
}
fails=0
# try <what> <command> <standby state> <standby rows> <move rc> <check rc> <expected actions> <text or "">
try() {
	echo primary >"$T/state-vaulthost"; echo "$3" >"$T/state-sbhost"
	echo same >"$T/rows-vaulthost"; echo "$4" >"$T/rows-sbhost"
	echo "$5" >"$T/rc-move"; echo "$6" >"$T/rc-check"; : >"$T/log"
	out=$(FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh "$HERE/../estate.sh" key-custody keyring "$2" 2>&1) || true
	got=$(tr '\n' ' ' <"$T/log" | sed 's/ $//')
	if [ "$got" = "$7" ] && printf '%s' "$out" | grep -qF "$8"; then echo "ok   $1"; return; fi
	echo "FAIL $1: did '$got', want '$7' and '$8'"; printf '%s\n' "$out" | sed 's/^/     /'; fails=$((fails + 1))
}
inventory
try "no KMS in the inventory" move standby same 0 0 "" "has no KEY_CUSTODY"
inventory KEY_CUSTODY=some-kms
lent="lend@vaulthost move@vaulthost takeback@vaulthost"
try "a move" move standby same 0 0 "$lent copy@vaulthost" "keyring: moved"
try "a move that fails gives the identity back" move standby same 1 0 "$lent" "on the keys it had"
try "stored cards that were not read back: it says what the vault runs on" move standby same 3 0 "$lent copy@vaulthost" "runs on the wrapped keys"
echo 1 >"$T/rc-lend"
try "a send that breaks off gives it back too" move standby same 0 0 "lend@vaulthost takeback@vaulthost" "could not send"
rm "$T/rc-lend"
try "no standby, no move" move down same 0 0 "" "nothing has been moved"
try "a standby with other rows, no move" move standby other 0 0 "" "nothing has been moved"
try "check asks both sides" check standby other 0 0 "check@vaulthost" "keep the old copies"
try "a clean check" check standby same 0 0 "check@vaulthost copy@vaulthost" "clean, on the primary and the standby"
try "nothing is destroyed unless the vault's check is clean" forget standby same 0 1 "check@vaulthost" "the old copies stay"
try "nothing is destroyed unless the standby's is" forget standby other 0 0 "check@vaulthost" "the old copies stay"
try "forget names the copy it was given first" forget standby same 0 0 "check@vaulthost copy@vaulthost forget $digest@vaulthost" ""

# The copy may be the only one: it is of one vault, and no copy of it is lost.
kept() { find "$T/state/kr" -maxdepth 1 -name 'copy-keyring*' | wc -l | tr -d ' '; }
was=$(kept)
try "a check with nothing new" check standby same 0 0 "check@vaulthost copy@vaulthost" "clean"
[ "$(kept)" = "$was" ] && echo "ok   makes no other copy" || { echo "FAIL $(kept) copies, there were $was"; fails=$((fails + 1)); }
echo rotated >"$T/host/etc/xogta/keyring/kms/kek"
try "a check after a rotation" check standby same 0 0 "check@vaulthost copy@vaulthost" "clean"
[ "$(kept)" = $((was + 1)) ] && grep -qr '^wrapped$' "$T"/state/kr/copy-keyring.*/etc && echo "ok   keeps the copy from before it" || { echo "FAIL the older copy is gone"; fails=$((fails + 1)); }
echo vault-two >"$T/vault-id"; echo another >"$T/host/etc/xogta/keyring/kms/kek"
try "a copy of another vault is not replaced" check standby same 0 0 "check@vaulthost" "may be the only copy of that vault"
grep -q rotated "$T/state/kr/copy-keyring/etc/xogta/keyring/kms/kek" && echo "ok   and is as it was" || { echo "FAIL the copy was replaced"; fails=$((fails + 1)); }
echo vault-one >"$T/vault-id"; echo wrapped >"$T/host/etc/xogta/keyring/kms/kek"

mv "$T/host" "$T/gone"
try "nothing is destroyed when no copy could be made" forget standby same 0 0 "check@vaulthost copy@vaulthost" "could not copy"
mv "$T/gone" "$T/host"

# Ctrl-C while the vault host works.
: >"$T/slow"; echo 0 >"$T/rc-move"; echo same >"$T/rows-sbhost"; : >"$T/log"
FAKE=$T PATH="$T/bin:$PATH" INVENTORY=$T/inventory ESTATE_STATE=$T/state sh -c 'trap - INT; exec sh "$0" key-custody keyring move' "$HERE/../estate.sh" >/dev/null 2>&1 &
pid=$!
n=0; until [ -e "$T/moving" ] || [ $n -ge 50 ]; do n=$((n + 1)); sleep 0.1; done
kill -TERM "$pid"; wait "$pid" 2>/dev/null || true
if grep -q takeback "$T/log"; then echo "ok   an interrupted move gives the identity back"; else echo "FAIL an interrupted move left the identity"; fails=$((fails + 1)); fi
[ "$fails" = 0 ] || exit 1
