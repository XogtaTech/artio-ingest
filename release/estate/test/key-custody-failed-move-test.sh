#!/bin/sh
# A move that does not finish, on a host: roles/*/key-custody.sh. The vault must not
# be restarted for a KMS that will refuse it, nothing half-made may stay, and the
# next try must not need anyone to delete a key directory by hand.
#
#   release/estate/test/key-custody-failed-move-test.sh
#
# Needs Docker, as key-custody-host-test.sh does and for the same reason; ROLE_DIR
# points it at other copies of the scripts, in keyring/ and custody/, and lib.sh.
# What a stand-in answers is in /f: may-open (whether the service's own identity may
# open its keys), comes-up (whether the units do), and restarts, the log of them.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROLES=${ROLE_DIR:-$HERE/../roles} LIB=${ROLE_DIR:-$HERE/..}/lib.sh
box=$(docker run -d ubuntu:24.04 sleep 900)
trap 'docker rm -f -v "$box" >/dev/null' EXIT
docker exec "$box" mkdir -p /src/keyring /src/custody
for r in keyring custody; do docker cp -q "$ROLES/$r/key-custody.sh" "$box:/src/$r/"; done
docker cp -q "$LIB" "$box:/src/"
docker exec -i "$box" sh -s <<'BOX'
set -u
(apt-get update -q && apt-get install -yq --no-install-recommends openssl jq) >/dev/null 2>&1 || { echo "FAIL installing jq"; exit 1; }
S=/usr/local/bin
mkdir -p /f /etc/systemd/system /etc/xogta/keyring /etc/xogta/custody /run/xogta
for r in keyring custody; do
	mkdir -p /opt/xogta/$r/current/bin /opt/xogta/$r/current/role
	cp /src/lib.sh "/src/$r/key-custody.sh" /opt/xogta/$r/current/role/
done
useradd -r keyvault; useradd -r tok
cat >/etc/xogta/estate.conf <<'X'
THIS_BIND_IP=127.0.0.1
KEY_CUSTODY=vault-transit
KMS_KEY_KEYRING=transit/o
KMS_KEY_KEYRING_RESTRICTED=transit/r
KMS_KEY_CUSTODY_INDEX=transit/i
KMS_KEY_CUSTODY_DEK=transit/d
X
echo 'KEYRING_CUSTODY_ARGS -kek-version 1' >/etc/systemd/system/xogta-artio-keyringd.service
for u in hmacsvc vaultsvc tokenize gateway; do echo 'HMAC_CUSTODY_ARGS' >/etc/systemd/system/xogta-tok-$u.service; done
for i in keyring custody-hmac custody-vault; do mkdir -p /etc/xogta/kms.pushed/$i; echo WHO=$i >/etc/xogta/kms.pushed/$i/kms.env; done
cat >$S/systemctl <<'X'
#!/bin/sh
case "$*" in
	restart* ) echo "$*" >>/f/restarts ;;
	*NRestarts* ) if [ "$(cat /f/comes-up)" = yes ]; then echo 0; else echo 9; fi ;;
	*ExecMainStart* ) echo x ;;
esac
X
# Not ready only on wrapped keys, and only when the units are to fail.
cat >$S/curl <<'X'
#!/bin/sh
if [ "$(cat /f/comes-up)" = yes ] || { [ ! -e /etc/xogta/keyring-kms.env ] && [ ! -e /etc/xogta/custody-kms-hmac.env ]; }; then echo 200; else echo 000; fi
X
cat >$S/psql <<'X'
#!/bin/sh
case "$*" in *"count(*)"* ) echo 1 ;; *coalesce* ) echo 0 ;; * ) echo 11111111-1111-1111-1111-111111111111 ;; esac
X
cat >$S/journalctl <<'X'
#!/bin/sh
case "$*" in
	*keyringd* ) echo '{"msg":"kek check: opens rows recorded under this version","kind":"operational","version":1,"rows_tried":5,"rows_opened":5}' ;;
	*vaultsvc* ) echo '{"msg":"key check: opens rows recorded under this version","kind":"dek","version":1,"rows_tried":5,"rows_opened":5}' ;;
	* ) echo '{"msg":"key check: k_index","kind":"k_index","index":"pan_index","result":"matches"}' ;;
esac
X
cat >$S/vault <<'X'
#!/bin/sh
case "$*" in *"metadata get"* ) echo '{"data":{"versions":{"1":{"deletion_time":"","destroyed":false}}}}' ;; * ) cat >/dev/null 2>&1; echo t ;; esac
X
cat >/opt/xogta/keyring/current/bin/artio-keyringd <<'X'
#!/bin/sh
case " $* " in
*" -wrap-kek "* ) read -r k || true; echo "artio-wrapped-key-v1.$k" ;;
*" -match-hex-keks "* ) [ "$(cat /f/may-open)" = yes ] && echo matched || { echo '{"level":"ERROR","msg":"permission denied"}' >&2; exit 1; } ;;
esac
X
cat >/opt/xogta/custody/current/bin/tok-keys <<'X'
#!/bin/sh
cmd=$1 key='' v='' dir=''
while [ $# -gt 0 ]; do case $1 in -key ) key=$2 ;; -version ) v=$2 ;; -wrapped-keys ) dir=$2 ;; esac; shift; done
case $cmd in
move ) if [ -e "/f/wrap-fails-$key" ]; then echo refused >&2; exit 1; fi; echo wrapped >"$dir/$key.$v" ;;
match ) [ -s "$dir/$key.$v" ] || exit 1; [ "$(cat /f/may-open)" = yes ] && echo "$key same" || { echo '{"level":"ERROR","msg":"tok-keys failed","error":"permission denied"}'; exit 1; } ;;
esac
X
chmod +x $S/* /opt/xogta/*/current/bin/*
cd /etc/xogta
echo aa >keyring/kek; echo bb >keyring/kek-restricted; echo 'postgres://u:p@localhost:1/keyring?x' >keyring/dsn; : >keyring.env
echo 'postgres://u:p@localhost:1/tokenization?x' >custody/vaultsvc-dsn; echo s >custody/hmac-secret-id; echo s >custody/vaultsvc-secret-id
printf "VAULT_ADDR='https://127.0.0.1:8200'\nVAULT_CACERT='/x'\nHMAC_RID='h'\nVAULT_RID='v'\n" >custody-runtime.env
fails=0
run() { # run <vault> <command>
	mkdir -p /run/xogta/kms-custodian; echo A=1 >/run/xogta/kms-custodian/kms.env; : >/f/restarts
	sh /opt/xogta/$1/current/role/key-custody.sh "$2" >/f/out 2>&1
}
left() { find /etc/xogta \( -name '*.new' -o -name 'keys*' -o -name 'kms' -o -name '*kms*.env' \) ! -path '/etc/xogta/kms*' -print | grep -v '^/etc/xogta/kms' | tr '\n' ' '; }
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; sed 's/^/     /' /f/out | tail -5; fails=1; }
for v in keyring custody; do
	echo yes >/f/comes-up; echo no >/f/may-open
	run $v move && bad "$v: moved to a KMS that refuses the service" || {
		[ ! -s /f/restarts ] && ok "$v: refused by the KMS, and the vault was not restarted" || bad "$v: the vault was restarted for nothing: $(tr '\n' ';' </f/restarts)"
		[ -z "$(left)" ] && ok "$v: nothing half-made stays" || bad "$v: left behind: $(left)"
	}
	echo yes >/f/may-open; echo no >/f/comes-up
	t=$(date +%s); run $v move && bad "$v: moved, though it did not come up" || {
		t=$(($(date +%s) - t)); [ $t -lt 60 ] && ok "$v: units that fail for good are not waited for" || bad "$v: went back after ${t}s"
		[ -z "$(left)" ] && ok "$v: went back, and nothing half-made stays" || bad "$v: left behind after going back: $(left)"
	}
	echo yes >/f/comes-up
	run $v back && bad "$v: went back from files" || { [ ! -s /f/restarts ] && ok "$v: back on files is refused without a restart" || bad "$v: back on files restarted it"; }
	# As an earlier release, or a host that lost power, leaves it.
	case $v in custody ) mkdir -p custody/keys custody/keys.aB3dE6; echo old >custody/keys/k_index.1 ;; * ) mkdir -p keyring/kms; echo old >keyring/kms/kek.new ;; esac
	if run $v move; then ok "$v: the next move clears an unfinished one itself"; else bad "$v: the next move is refused"; fi
	[ -z "$(find /etc/xogta -name 'keys.*' -o -name '*.new')" ] || bad "$v: the unfinished one stays: $(find /etc/xogta -name 'keys.*' -o -name '*.new')"
	rm -rf /etc/xogta/keyring-kms.env /etc/xogta/custody-kms-*.env /etc/xogta/keyring/kms /etc/xogta/custody/keys /etc/xogta/kms
done
: >/f/wrap-fails-dek
run custody move && bad "custody: moved without a DEK" || { [ -z "$(left)" ] && ok "custody: a wrap that breaks off leaves nothing" || bad "custody: left behind by a wrap that broke off: $(left)"; }
exit $fails
BOX
