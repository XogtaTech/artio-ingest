#!/bin/sh
# roles/keyring/key-custody.sh on a host: that no hex KEK is destroyed unless every
# wrapped one is there, opens and is the same key at that moment, and is kept
# somewhere else as well. The vault that runs opened them when it started and its
# journal says so throughout; that must not be enough.
#
#   release/estate/test/key-custody-host-test.sh
#
# Needs Docker: the script owns /etc/xogta. The script and lib.sh are the real ones.
# systemctl, journalctl, curl, psql and artio-keyringd are stand-ins; what the
# daemon's -match-hex-keks proves is tested in artio-keyring, and with a real KMS in
# key-custody-estate.sh.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
box=$(docker run -d ubuntu:24.04 sleep 600)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
docker exec "$box" mkdir /src
docker cp -q "${ROLE_DIR:-$HERE/../roles/keyring}/key-custody.sh" "$box:/src/"
docker cp -q "${ROLE_DIR:-$HERE/..}/lib.sh" "$box:/src/"
docker exec -i "$box" sh -s <<'BOX'
set -u
command -v openssl >/dev/null || { apt-get update -q && apt-get install -yq --no-install-recommends openssl; } >/dev/null 2>&1
B=/opt/xogta/keyring/current/bin R=/opt/xogta/keyring/current/role
mkdir -p $B $R /etc/systemd/system /etc/xogta/keyring /etc/xogta/kms.pushed/keyring /run/xogta
cp /src/lib.sh /src/key-custody.sh $R/
useradd -r keyvault
cat >/etc/xogta/estate.conf <<'X'
THIS_BIND_IP=127.0.0.1
KEY_CUSTODY=vault-transit
KMS_KEY_KEYRING=transit/o
KMS_KEY_KEYRING_RESTRICTED=transit/r
X
echo 'KEYRING_CUSTODY_ARGS -kek-version 3' >/etc/systemd/system/xogta-artio-keyringd.service
echo A=1 >/etc/xogta/kms.pushed/keyring/kms.env
S=/usr/local/bin
printf '#!/bin/sh\necho 200\n' >$S/curl
printf '#!/bin/sh\necho 11111111-1111-1111-1111-111111111111\n' >$S/psql
printf '#!/bin/sh\nexit 0\n' >$S/systemctl
cat >$S/journalctl <<'X'
#!/bin/sh
echo '{"level":"INFO","msg":"kek check: opens rows recorded under this version","kind":"operational","version":3,"rows_tried":5,"rows_opened":5}'
X
# Wraps by writing the key down; opens by reading it back.
cat >$B/artio-keyringd <<'X'
#!/bin/sh
P=artio-wrapped-key-v1.
norm() { [ -s "$1" ] && tr ',' '\n' <"$1" | sed -e "s/$P//" -e '/^$/d' | sort; }
case " $* " in
*" -wrap-kek "* ) read -r k || true; echo "$P$k"; exit ;;
*" -match-hex-keks "* )
	for v in KEK KEK_RESTRICTED KEK_PRIOR KEK_RESTRICTED_PRIOR; do
		eval "w=\${ARTIO_KEYRING_${v}_FILE:-} h=\${ARTIO_KEYRING_${v}_HEX_FILE:-}"
		if [ -n "$w" ] && ! grep -q "$P" "$w"; then echo '{"level":"ERROR","msg":"not a wrapped key"}' >&2; exit 1; fi
		[ "$(norm "$w")" = "$(norm "$h")" ] || { echo '{"level":"ERROR","msg":"not the one in the hex file"}' >&2; exit 1; }
	done
	echo "matched" ;;
esac
X
chmod +x $S/* $B/*
cd /etc/xogta/keyring
fails=0
fresh() {
	rm -rf /etc/xogta/keyring/kms /etc/xogta/keyring-kms.env /etc/xogta/kms
	mkdir -p /run/xogta/kms-custodian; echo A=1 >/run/xogta/kms-custodian/kms.env
	echo 333333aa >kek; echo 444444aa >kek-restricted; printf '1:111111aa,2:222222aa' >kek-prior # no newline
	echo 'postgres://u:p@localhost:1/keyring?x' >dsn; : >/etc/xogta/keyring.env
	sh $R/key-custody.sh move >/tmp/move 2>&1 || { cat /tmp/move; echo "FAIL the move"; exit 1; }
	digest=$(sh $R/key-custody.sh digest)
}
hex_left() { [ -s kek ] && [ -s kek-restricted ] && [ -s kek-prior ]; }
refuses() { # refuses <what> <words> [<digest>]
	if out=$(sh $R/key-custody.sh forget "${3:-$digest}" 2>&1); then echo "FAIL $1: forgot"; fails=1
	elif ! hex_left; then echo "FAIL $1: refused, and a hex KEK is gone"; fails=1
	elif ! echo "$out" | grep -q -- "$2"; then echo "FAIL $1: $out"; fails=1
	else echo "ok   $1"; fi
}
fresh
[ "$(grep -c artio-wrapped kms/kek-prior)" = 2 ] && echo "ok   every prior KEK is wrapped, the last one too" || { echo "FAIL a prior KEK was lost"; fails=1; }
[ ! -e /run/xogta/kms-custodian ] && echo "ok   the custodian's identity is gone from the host" || { echo "FAIL the identity stayed"; fails=1; }
rm -f kms/kek; digest=$(sh $R/key-custody.sh digest); refuses "a wrapped KEK that is gone" "the wrapped ones"
fresh; chmod 600 kms/kek-restricted; echo garbage >kms/kek-restricted; digest=$(sh $R/key-custody.sh digest); refuses "a wrapped KEK that is garbage" "not a wrapped key"
fresh; chmod 600 kms/kek; echo artio-wrapped-key-v1.999999aa >kms/kek; digest=$(sh $R/key-custody.sh digest); refuses "a wrapped KEK that is another key" "not the one in the hex file"
fresh; chmod 600 kms/kek-prior; sed -i 1d kms/kek-prior; digest=$(sh $R/key-custody.sh digest); refuses "a prior version that is missing" "the wrapped ones"
fresh; chmod 600 kms/kek-prior; echo 4:artio-wrapped-key-v1.aa >>kms/kek-prior; digest=$(sh $R/key-custody.sh digest); refuses "a wrapped version with no hex" "the wrapped ones"
fresh; refuses "no copy elsewhere" "copy kept elsewhere" 0000
fresh; chmod 600 kms/kek; echo artio-wrapped-key-v1.999999aa >kms/kek; refuses "files changed since the copy" "copy kept elsewhere"
printf '1:111111aa' >kek-prior
if sh $R/key-custody.sh back >/tmp/back 2>&1; then echo "FAIL went back without a KEK that is wrapped"; fails=1; else echo "ok   back needs every version it would return to"; fi
fresh
if sh $R/key-custody.sh forget "$digest" >/tmp/forget 2>&1 && [ -z "$(ls | grep '^kek')" ] && [ -s kms/kek ]; then echo "ok   forget, when all of it is proved"; else cat /tmp/forget; echo "FAIL forget"; fails=1; fi

# What goes to the operator's machine.
fresh
echo 555555aa >.kek.new; echo 666666aa >kek.bak; mkdir -p kms.move; echo 777777aa >kms.move/kek; echo x >kms/kek.bak
sh $R/key-custody.sh copy >/tmp/c.tar 2>/tmp/out || cat /tmp/out
if tar -tf /tmp/c.tar | grep -q 'keyring/kms/kek$' && tar -xOf /tmp/c.tar | grep -q '^artio-wrapped' && ! tar -xOf /tmp/c.tar | grep -q '[34567]\{6\}aa$\|^x$' || [ -z "$(tar -xOf /tmp/c.tar | grep -v artio-wrapped | grep '[34567]\{6\}aa')" ]; then
	if tar -tf /tmp/c.tar | grep -q 'new$\|bak$\|move'; then echo "FAIL the copy took: $(tar -tf /tmp/c.tar | xargs)"; fails=1; else echo "ok   the copy takes what it names, and no key left lying there"; fi
else echo "FAIL the copy holds a KEK in the clear"; fails=1; fi
chmod 600 kms/kek; echo 333333aa >kms/kek
if sh $R/key-custody.sh copy >/tmp/c.tar 2>/tmp/out; then echo "FAIL copied a KEK in the clear, under a wrapped one's name"; fails=1; else echo "ok   a file that is not wrapped is not copied"; fi

# A push brings another identity for a vault that runs.
if grep -q 'kms_identity <name> <user> \[' $R/lib.sh; then
	(
		. $R/lib.sh
		opens() { grep -q good "$1/kms.env"; }
		id() { cat /etc/xogta/kms/keyring/kms.env; }
		push() { rm -rf /etc/xogta/kms.pushed/keyring; mkdir -p /etc/xogta/kms.pushed/keyring; echo "$1" >/etc/xogta/kms.pushed/keyring/kms.env; kms_identity keyring keyvault opens >/tmp/out 2>&1; }
		rm -rf /etc/xogta/kms; push VAULT_ADDR=good-1; [ "$(id)" = VAULT_ADDR=good-1 ] || exit 1
		push VAULT_ADDR=another-kms; [ "$(id)" = VAULT_ADDR=good-1 ] && grep -q "VAULT_ADDR='good-1'" /etc/xogta/kms/keyring.env && grep -q "does not open its keys" /tmp/out || exit 1
		push VAULT_ADDR=good-2; [ "$(id)" = VAULT_ADDR=good-2 ] && [ ! -e /etc/xogta/kms/keyring.new ]
	) && echo "ok   a pushed identity that does not open the keys is not taken" || { echo "FAIL a pushed identity that opens nothing was taken"; fails=1; }
else echo "FAIL a pushed identity is taken without a look"; fails=1; fi
exit $fails
BOX
