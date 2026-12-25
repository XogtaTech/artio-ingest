#!/bin/sh
# estate.sh backup-keys: the keyring's keys leave their host only encrypted for whoever keeps
# the copy, who opens it offline; and verify warns until that has happened. With real openssl
# and the real scripts; the vault's program and database are stubs.
#
#   release/estate/test/backup-keys-test.sh
#
# Needs Docker.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
if [ "${1:-}" != in-the-box ]; then
	box=$(docker run -d --init ubuntu:24.04 sleep 3600); trap 'docker rm -f -v "$box" >/dev/null' EXIT
	docker exec "$box" sh -c 'apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends openssl python3' >/dev/null 2>&1
	docker cp -q "$HERE/.." "$box:/estate"; docker cp -q "$HERE/../../../docs/ESTATE.md" "$box:/ESTATE.md"
	docker exec "$box" sh /estate/test/backup-keys-test.sh in-the-box; exit
fi
fails=0 print=none; ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; tail -n 8 /tmp/out | sed 's/^/     /'; fails=$((fails + 1)); }
mkdir -p /work/estate-state /holder /opt/xogta/keyring/current/bin /etc/xogta/keyring /etc/xogta/tls /etc/systemd/system; cd /work
useradd -r keyvault
hex() { openssl rand -hex 32; }
for k in kek kek-restricted api-token; do hex >/etc/xogta/keyring/$k; done
echo 'postgres://keyvault_app:SECRET-OF-THE-DATABASE@localhost:5432/keyring?sslmode=verify-full&pool_max_conns=9' >/etc/xogta/keyring/dsn
chown keyvault /etc/xogta/keyring/*; chmod 0400 /etc/xogta/keyring/*
echo "ARTIO_KEYRING_KEK_FILE='/etc/xogta/keyring/kek'" >/etc/xogta/keyring.env; echo "PG_APP_PASS='SECRET-OF-THE-DATABASE'" >/etc/xogta/keyring-db.env
echo 'ExecStart=/opt/x -kek-version 1 -require-secret-files' >/etc/systemd/system/xogta-artio-keyringd.service
# The program of a release that can check the keys: they open the rows unless /tmp/other-keys.
cat >/opt/xogta/keyring/current/bin/artio-keyringd <<'X'
#!/bin/sh
case $* in
	-h ) echo "  -migrate" >&2; [ -e /tmp/older-release ] || echo "  -check-keks" >&2 ;;
	*"-kek-version 1 -check-keks"* ) [ -n "$ARTIO_KEYRING_KEK_FILE" ] || exit 3; [ ! -e /tmp/other-keys ] || { echo "KEK 1 opens none of the rows" >&2; exit 1; }; echo opened; echo checked >>/tmp/checked ;;
esac
X
printf '#!/bin/sh\n[ "$PGUSER/$PGPASSWORD/$PGHOST/$PGPORT/$PGDATABASE" = keyvault_app/SECRET-OF-THE-DATABASE/localhost/5432/keyring ] || exit 2\n[ ! -e /tmp/no-database ] || exit 2\necho 11111111-2222-3333-4444-555555555555\n' >/usr/local/bin/psql
# Whatever crosses between the two machines is kept, to look for secrets in it.
cat >/usr/local/bin/ssh <<'X'
#!/bin/sh
cat >/tmp/sent; cat /tmp/sent >>/tmp/crossed
[ ! -e /tmp/silent ] || exit 255
[ -e /tmp/no-greeting ] || echo "Welcome. 3 updates can be applied."
sh -s </tmp/sent >/tmp/came 2>/tmp/said; rc=$?
if [ -e /tmp/cut ]; then head -c 900 /tmp/came; else cat /tmp/came; fi; cat /tmp/said >&2; cat /tmp/came /tmp/said >>/tmp/crossed; exit $rc
X
chmod +x /opt/xogta/keyring/current/bin/artio-keyringd /usr/local/bin/*
cat >estate.inventory <<'X'
ESTATE_NAME=lab
VERSION=1.0.0
TRANSPORT=vlan
PRIVATE_CIDR=10.0.0.0/24
HOSTS="
kr     keyring  203.0.113.11  10.0.0.11
kr-sb  standby  203.0.113.12  10.0.0.12  STANDBY_OF=keyring
"
X
estate() { sh /estate/estate.sh "$@" >/tmp/out 2>&1; }
says() { grep -q -- "$1" /tmp/out; }
# cert <name> <key options> <use>
cert() { openssl req -x509 -newkey $2 -nodes -days 30 -subj "/CN=$1" -addext "keyUsage=critical,$3" -keyout /holder/$1.key -out /holder/$1.pem 2>/dev/null; }
cert rsa rsa:3072 keyEncipherment; cert ec "ec -pkeyopt ec_paramgen_curve:P-384" keyAgreement; cert signs rsa:2048 digitalSignature; cert other rsa:2048 keyEncipherment
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=estate -keyout estate-state/ca.key -out estate-state/ca.pem 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=kr -keyout /holder/host.key -out /tmp/h.csr 2>/dev/null; openssl x509 -req -in /tmp/h.csr -CA estate-state/ca.pem -CAkey estate-state/ca.key -days 9 -out /holder/host.pem 2>/dev/null
faketime() { openssl x509 -req -in /tmp/h.csr -signkey /holder/host.key -not_before 20200101000000Z -not_after 20200102000000Z -out /holder/old.pem 2>/dev/null || cp /dev/null /holder/old.pem; }
faketime
# warned: what verify says of it, asked the way verify asks.
warned() { sed '/^case ${1:-} in$/,$d' /estate/estate.sh >/tmp/part.sh; sh -c '. /tmp/part.sh; RELEASE_LIB=$(cat /estate/lib.sh); load_inventory; promote_sides keyring; keys_backed_up' >/tmp/out 2>&1; }

warned && says "its two KEKs are on kr and nowhere else" && says "Run estate.sh backup-keys keyring --for" && ok "verify warns while there is no copy" || bad "verify without a copy"
for kind in rsa ec; do
	[ $kind = rsa ] || : >/tmp/no-greeting # a login there prints something, or nothing
	if estate backup-keys keyring --for /holder/$kind.pem; then ok "a copy for a certificate ($kind)"; else bad "a copy ($kind)"; continue; fi
	file=$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1); print=$(sed -n 's/^.*  fingerprint //p' /tmp/out)
	says "rows: checked" && [ -s /tmp/checked ] && ok "  the keys were checked against the vault's rows first" || bad "  the keys were not checked"
	[ "$(stat -c %a "$file")" = 600 ] && [ -z "$(ls -d /run/xogta-keys.* 2>/dev/null)" ] && ok "  nothing stays on the host" || bad "  left: $(ls -d /run/xogta-keys.*)"
	mkdir -p "/holder/$kind"; cp "$file" /estate/estate.sh "/holder/$kind/"
	how=$(sed -n 's/.*There: sh \(estate.sh backup-keys --verify .* --key\) <private key>.*/\1/p' /tmp/out)
	(cd "/holder/$kind" && sh $how ../$kind.key) >/tmp/out 2>&1 && says "fingerprint $print" && says "vault 11111111-2222-3333-4444-555555555555" && says "keys kek, kek-restricted" && ok "  who has the key opens it, offline, and reads the same fingerprint" || bad "  --verify ($kind)"
	[ "$(ls "/holder/$kind" | wc -l)" = 2 ] && ok "  which writes nothing" || bad "  --verify left $(ls /holder/$kind)"
	(cd "/holder/$kind" && sh $how ../other.key) >/tmp/out 2>&1 && bad "  it opens with another key" || { says "This copy does not count" && ok "  another key does not open it" || bad "  another key"; }
	python3 -c 'import sys; b = bytearray(open(sys.argv[1], "rb").read()); b[-200] ^= 1; open(sys.argv[2], "wb").write(b)' "$file" /holder/changed; head -c 1500 "$file" >/holder/short
	for w in changed short; do sh /estate/estate.sh backup-keys --verify /holder/$w --key /holder/$kind.key >/tmp/out 2>&1 && bad "  one that is $w opens" || ok "  one that is $w does not count"; done
	sleep 1
done
rm -f /tmp/leak; for f in /etc/xogta/keyring/kek /etc/xogta/keyring/kek-restricted /etc/xogta/keyring/api-token; do grep -rqaF "$(cat $f)" /work /tmp/crossed && echo "$f" >>/tmp/leak; done; grep -rqaF SECRET-OF-THE-DATABASE /work /tmp/crossed && echo database >>/tmp/leak
[ ! -e /tmp/leak ] && ok "no secret is on the operator's machine, nor crossed to it in the clear" || bad "in the clear: $(cat /tmp/leak)"
warned && says "no copy that has all of its keys has been opened" && ok "verify goes on warning: nobody said that it opens" || bad "verify with a copy that nobody opened"
estate backup-keys keyring --opened 0123 && bad "a fingerprint of no copy was taken" || ok "a fingerprint of no copy is refused"
estate backup-keys keyring --opened "$print" && warned && [ ! -s /tmp/out ] && grep -q "the copy $print was opened" estate-state/fence-audit.log && ok "after --opened it is quiet, and that is on file" || bad "after --opened"
mv /etc/xogta/keyring/kek /etc/xogta/keyring/kek-prior; hex >/etc/xogta/keyring/kek; chown keyvault /etc/xogta/keyring/kek; chmod 0400 /etc/xogta/keyring/kek
warned && says "no copy that has all of its keys has been opened" && ok "a new key: it warns again" || bad "after a new key"
rm /etc/xogta/keyring/kek-prior
: >/tmp/other-keys; n=$(ls estate-state/kr | wc -l); estate backup-keys keyring --for /holder/rsa.pem && bad "keys that open no row were copied" || { says "KEK 1 opens none of the rows" && [ "$(ls estate-state/kr | wc -l)" = "$n" ] && ok "keys that open no row: no copy, and it says why" || bad "keys that open no row"; }; rm /tmp/other-keys
: >/tmp/older-release; estate backup-keys keyring --for /holder/rsa.pem && says "rows: not checked: this release of the keyring cannot" && ok "a release that cannot check them: a copy, and it says so" || bad "an older release"; rm /tmp/older-release
for w in no-database cut silent; do : >/tmp/$w; estate backup-keys keyring --for /holder/rsa.pem && bad "a copy with $w" || { [ -z "$(ls estate-state/kr/*.new 2>/dev/null)" ] && ok "$w: no copy, and nothing half made stays" || bad "$w left something"; }; rm /tmp/$w; done
: >/tmp/silent; warned && says "did not say which keys it has" && ok "a host that does not answer verify is no host without a copy" || bad "verify of a silent host"; rm /tmp/silent
for w in "signs is not for encryption" "host is one of this estate" "old has expired\|old.pem is no certificate" "none is no certificate"; do c=${w%% *}; estate backup-keys keyring --for /holder/$c.pem && bad "a certificate that is no good: $w" || { grep -q "$c.pem ${w#* }\|${w#*|}" /tmp/out && ok "refused: $c.pem" || bad "why $c.pem is refused"; }; done
# Where its keys are cannot be told: no copy, and why.
C=/etc/xogta/keyring/kms/active/current; n=$(ls estate-state/kr | wc -l)
none_made() { estate backup-keys keyring --for /holder/rsa.pem && { bad "$1: a copy was made"; return; }; says "$2" && [ "$(ls estate-state/kr | wc -l)" = "$n" ] && warned && says "cannot be told: .*$2" && ok "no copy, and why, also from verify: $1" || bad "$1"; }
: >/etc/xogta/keyring-kms.env; none_made "a KMS, and no key set" "no whole key set"; mkdir -p $C; echo {} >$C/set.json; : >$C/operational.1; none_made "a key set without the restricted KEK" "no whole key set"
rm /etc/xogta/keyring-kms.env; none_made "a key set, and nothing that uses it" "nothing that says whether the vault uses it"
: >/etc/xogta/keyring-kms.env; : >$C/restricted.1; mkdir -p /run/xogta/key-custody; none_made "keys that are being moved" "being moved or restored"; rm -r /run/xogta/key-custody
estate backup-keys keyring --for /holder/rsa.pem && says "in a KMS, so there is nothing to copy here" && warned && says "these copies, made before, open the vault without it: keys-keyring-" && ok "in a KMS there is nothing to copy, and the copies made before are named" || bad "keys in a KMS"
estate backup-keys keyring --opened "$print" && says "opens the vault without it, until a KEK is added" && ok "  by --opened too" || bad "--opened with keys in a KMS"
mv estate-state/kr/keys-keyring.copies /tmp/copies; warned && [ ! -s /tmp/out ] && ok "  and with no copy verify is quiet" || bad "keys in a KMS, and no copy"; mv /tmp/copies estate-state/kr/keys-keyring.copies
rm -r /etc/xogta/keyring-kms.env /etc/xogta/keyring/kms; mv /etc/xogta/keyring/kek-restricted /tmp/r; none_made "one KEK of the two" "does not have both KEKs"; mv /tmp/r /etc/xogta/keyring/kek-restricted
# A copy whose keys the vault does not use any more.
estate backup-keys keyring --opened "$print" && says "a key by now that this copy lacks" && ok "a copy that lacks a newer key says so" || bad "a copy that lacks a key"
cp -p /etc/xogta/keyring/kek-restricted /tmp/r; hex >/tmp/r2; cat /tmp/r2 >/etc/xogta/keyring/kek-restricted
estate backup-keys keyring --opened "$print" && says "it has no key that the vault uses now" && warned && says "has no key that the vault uses now. It would not bring this vault back" && ok "one with none of the vault's keys says so, also in verify" || bad "a copy with no key in use"
cat /tmp/r >/etc/xogta/keyring/kek-restricted
estate backup-keys keyring --for /holder/rsa.pem; new=$(sed -n 's/^.*  fingerprint //p' /tmp/out); estate backup-keys keyring --opened "$new" && says "it has every key that the vault uses now" && ok "and one with all of them says that" || bad "a copy with every key"
# The way back, as docs/ESTATE.md has it.
estate backup-keys keyring --for /holder/ec.pem; cp "$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1)" /holder/; cp -a /etc/xogta /tmp/was; rm -rf /etc/xogta/keyring /etc/xogta/keyring*.env
back=$(sed -n 's/^    \(openssl cms -decrypt .*\)/\1/p' /ESTATE.md | sed -e "s/keys-keyring-<time>.cms/$(basename /holder/keys-keyring-*.cms)/" -e 's/holder.key/ec.key/')
(cd /holder && sh -c "$back") >/tmp/out 2>&1 && diff -r /tmp/was/keyring /etc/xogta/keyring && diff /tmp/was/keyring-db.env /etc/xogta/keyring-db.env && [ "$(stat -c '%U %a' /etc/xogta/keyring/kek)" = "keyvault 400" ] && ok "the command in the documentation puts every file back, with its owner and mode" || { ls -laR /etc/xogta >>/tmp/out; bad "putting the keys back"; }
[ ! -e /etc/xogta/LIST ] && [ ! -e /LIST ] || bad "the list was put back too"
[ "$fails" = 0 ]
