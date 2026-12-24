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
act=$(printf '%s\n' "$last" | sed -n 's/^env ACT=\([a-z]*\).*/\1/p')
case $act in
	state ) cat "$FAKE/state-$host"; exit ;;
	fingerprint ) cat "$FAKE/rows-$host"; exit ;;
esac
case $last in
	*key-custody.sh* ) c=${last##* }; echo "$c@$host" >>"$FAKE/log"; exit "$(cat "$FAKE/rc-$c" 2>/dev/null || echo 0)" ;;
	*"mkdir -p"*kms-custodian* ) echo "lend@$host" >>"$FAKE/log" ;;
	*"rm -rf /run/xogta/kms-custodian"* ) echo "takeback@$host" >>"$FAKE/log" ;;
esac
SSH
chmod +x "$T/bin/ssh"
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
try "a move" move standby same 0 0 "lend@vaulthost move@vaulthost takeback@vaulthost" "keyring: moved"
try "a move that fails gives the identity back" move standby same 1 0 "lend@vaulthost move@vaulthost takeback@vaulthost" "on the keys it had"
try "no standby, no move" move down same 0 0 "" "nothing has been moved"
try "a standby with other rows, no move" move standby other 0 0 "" "nothing has been moved"
try "check asks both sides" check standby other 0 0 "check@vaulthost" "keep the old copies"
try "a clean check" check standby same 0 0 "check@vaulthost" "clean, on the primary and the standby"
try "nothing is destroyed unless the vault's check is clean" forget standby same 0 1 "check@vaulthost" "the old copies stay"
try "nothing is destroyed unless the standby's is" forget standby other 0 0 "check@vaulthost" "the old copies stay"
try "forget" forget standby same 0 0 "check@vaulthost forget@vaulthost" ""
[ "$fails" = 0 ] || exit 1
