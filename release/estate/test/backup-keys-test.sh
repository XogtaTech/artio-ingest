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
fails=0; ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; tail -n 8 /tmp/out | sed 's/^/     /'; fails=$((fails + 1)); }
mkdir -p /work/estate-state /holder /opt/xogta/keyring/current/bin /etc/xogta/keyring /etc/xogta/tls /etc/systemd/system; cd /work
useradd -r keyvault
hex() { openssl rand -hex 32; }
for k in kek kek-restricted api-token; do hex >/etc/xogta/keyring/$k; done
echo 'postgres://keyvault_app:SECRET-OF-THE-DATABASE@localhost:5432/keyring?sslmode=verify-full&pool_max_conns=9' >/etc/xogta/keyring/dsn
chown keyvault /etc/xogta/keyring/*; chmod 0400 /etc/xogta/keyring/*
echo "ARTIO_KEYRING_KEK_FILE='/etc/xogta/keyring/kek'" >/etc/xogta/keyring.env; echo "PG_APP_PASS='SECRET-OF-THE-DATABASE'" >/etc/xogta/keyring-db.env
echo 'ExecStart=/opt/x -kek-version 3 -require-secret-files' >/etc/systemd/system/xogta-artio-keyringd.service
# The program of a release that can check the keys: they open the rows unless /tmp/other-keys.
cat >/opt/xogta/keyring/current/bin/artio-keyringd <<'X'
#!/bin/sh
case $* in
	-h ) echo "  -migrate" >&2; [ -e /tmp/older-release ] || echo "  -check-keks" >&2 ;;
	*"-kek-version 3 -check-keks"* ) cat "$ARTIO_KEYRING_DSN_FILE" >/tmp/dsn-used; [ ! -e /tmp/at-check ] || sh /tmp/at-check
		[ -s "$ARTIO_KEYRING_KEK_FILE" ] && [ -s "$ARTIO_KEYRING_KEK_RESTRICTED_FILE" ] && [ -s "$ARTIO_KEYRING_DSN_FILE" ] || exit 3; [ ! -e /tmp/other-keys ] || { echo "KEK 1 opens none of the rows" >&2; exit 1; }; echo opened; echo checked >>/tmp/checked ;;
esac
X
printf '#!/bin/sh\n[ "$PGUSER/$PGPASSWORD/$PGHOST/$PGPORT/$PGDATABASE" = keyvault_app/SECRET-OF-THE-DATABASE/localhost/5432/keyring ] || exit 2\n[ ! -e /tmp/no-database ] || exit 2\n[ ! -e /tmp/at-asked ] || sh /tmp/at-asked\ncat /tmp/vault-id\n' >/usr/local/bin/psql
# Whatever crosses between the two machines is kept, to look for secrets in it.
cat >/usr/local/bin/ssh <<'X'
#!/bin/sh
cat >/tmp/sent; cat /tmp/sent >>/tmp/crossed
[ ! -e /tmp/silent ] || exit 255
[ -e /tmp/no-greeting ] || echo "Welcome. 3 updates can be applied."
sh -s </tmp/sent >/tmp/came 2>/tmp/said; rc=$?
if [ -e /tmp/cut ]; then head -c 900 /tmp/came; else cat /tmp/came; fi; cat /tmp/said >&2; cat /tmp/came /tmp/said >>/tmp/crossed; exit $rc
X
echo 11111111-2222-3333-4444-555555555555 >/tmp/vault-id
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
cert rsa rsa:3072 keyEncipherment; cert weak rsa:2048 keyEncipherment; cert ec "ec -pkeyopt ec_paramgen_curve:P-384" keyAgreement; cert signs rsa:3072 digitalSignature; cert other rsa:3072 keyEncipherment
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=estate -keyout estate-state/ca.key -out estate-state/ca.pem 2>/dev/null
openssl req -newkey rsa:3072 -nodes -subj /CN=kr -keyout /holder/host.key -out /tmp/h.csr 2>/dev/null; openssl x509 -req -in /tmp/h.csr -CA estate-state/ca.pem -CAkey estate-state/ca.key -days 9 -out /holder/host.pem 2>/dev/null
faketime() { openssl x509 -req -in /tmp/h.csr -signkey /holder/host.key -not_before 20200101000000Z -not_after 20200102000000Z -out /holder/old.pem 2>/dev/null || cp /dev/null /holder/old.pem; }
faketime
# One made with the key of a vault's host, signed by nobody of the estate.
mkdir -p estate-state/kr; openssl req -x509 -newkey rsa:3072 -nodes -days 30 -subj /CN=kr -keyout estate-state/kr/host.key -out estate-state/kr/host.crt 2>/dev/null
openssl req -x509 -key estate-state/kr/host.key -days 30 -subj /CN=safe -out /holder/hostkey.pem 2>/dev/null
# copy <certificate> [<fingerprint>]: a copy for it, by the fingerprint that its holder reads out.
print_of() { openssl x509 -noout -fingerprint -sha256 -in "$1" 2>/dev/null | sed 's/.*=//'; }
copy() { estate backup-keys keyring --for "$1" --fingerprint "${2:-$(print_of "$1")}"; }
# warned: what verify says of it, asked the way verify asks.
warned() { sed '/^case ${1:-} in$/,$d' /estate/estate.sh >/tmp/part.sh; sh -c '. /tmp/part.sh; RELEASE_LIB=$(cat /estate/lib.sh); load_inventory; promote_sides keyring; keys_backed_up' >/tmp/out 2>&1; }

warned && says "its two KEKs are on kr and nowhere else" && says "Run estate.sh backup-keys keyring --for" && ok "verify warns while there is no copy" || bad "verify without a copy"
for kind in rsa ec; do
	[ $kind = rsa ] || : >/tmp/no-greeting # a login there prints something, or nothing
	if copy /holder/$kind.pem; then ok "a copy for a certificate ($kind)"; else bad "a copy ($kind)"; continue; fi
	file=$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1)
	says "rows: checked" && [ -s /tmp/checked ] && ok "  the keys were checked against the vault's rows first" || bad "  the keys were not checked"
	[ "$(stat -c %a "$file")" = 600 ] && [ -z "$(ls -d /run/xogta-keys.* 2>/dev/null)" ] && grep -q "for the certificate with the SHA-256 fingerprint $(print_of /holder/$kind.pem | tr -d : | tr A-F a-f)" estate-state/fence-audit.log && ok "  nothing stays on the host, and for whom it is, is on file" || bad "  left: $(ls -d /run/xogta-keys.*)"
	mkdir -p "/holder/$kind"; cp "$file" /estate/estate.sh "/holder/$kind/"
	how=$(sed -n 's/.*There: sh \(estate.sh backup-keys --verify .* --key\) <private key>.*/\1/p' /tmp/out)
	(cd "/holder/$kind" && sh $how ../$kind.key) >/tmp/out 2>&1 && says "kek-version 3" && says "vault 11111111-2222-3333-4444-555555555555" && says "keys kek, kek-restricted" && ok "  who has the key opens it, offline, and sees the word in it" || bad "  --verify ($kind)"
	word=$(sed -n 's/^  word //p' /tmp/out); ! grep -rqa "$word" /work /tmp/crossed && [ "${#word}" = 32 ] && ok "  which the operator's machine does not have" || bad "  the word is with the operator"
	[ "$(ls "/holder/$kind" | wc -l)" = 2 ] && ok "  which writes nothing" || bad "  --verify left $(ls /holder/$kind)"
	(cd "/holder/$kind" && sh $how ../other.key) >/tmp/out 2>&1 && bad "  it opens with another key" || { says "This copy does not count" && ok "  another key does not open it" || bad "  another key"; }
	python3 -c 'import sys; b = bytearray(open(sys.argv[1], "rb").read()); b[-200] ^= 1; open(sys.argv[2], "wb").write(b)' "$file" /holder/changed; head -c 1500 "$file" >/holder/short
	for w in changed short; do sh /estate/estate.sh backup-keys --verify /holder/$w --key /holder/$kind.key >/tmp/out 2>&1 && bad "  one that is $w opens" || ok "  one that is $w does not count"; done
	sleep 1
done
rm -f /tmp/leak; for f in /etc/xogta/keyring/kek /etc/xogta/keyring/kek-restricted /etc/xogta/keyring/api-token; do grep -rqaF "$(cat $f)" /work /tmp/crossed && echo "$f" >>/tmp/leak; done; grep -rqaF SECRET-OF-THE-DATABASE /work /tmp/crossed && echo database >>/tmp/leak
[ ! -e /tmp/leak ] && ok "no secret is on the operator's machine, nor crossed to it in the clear" || bad "in the clear: $(cat /tmp/leak)"
warned && says "no copy that has all of its keys has been opened" && ok "verify goes on warning: nobody said that it opens" || bad "verify with a copy that nobody opened"
for w in 0123 '.*' "$(cut -d' ' -f1 estate-state/kr/keys-keyring.copies | tail -n 1)" 0123456789abcdef0123456789abcdef; do estate backup-keys keyring --opened "$w" && bad "a word of no copy was taken: $w"; done; [ ! -e estate-state/kr/keys-keyring.opened ] && ok "a word of no copy is refused, and so is what the operator's machine knows" || bad "a word of no copy was taken"
estate backup-keys keyring --opened "$word" && warned && [ ! -s /tmp/out ] && grep -q "keys-keyring-.*cms was opened: the word in it was given" estate-state/fence-audit.log && ok "after --opened it is quiet, and that is on file" || bad "after --opened"
mv /etc/xogta/keyring/kek /etc/xogta/keyring/kek-prior; hex >/etc/xogta/keyring/kek; chown keyvault /etc/xogta/keyring/kek; chmod 0400 /etc/xogta/keyring/kek
warned && says "no copy that has all of its keys has been opened" && ok "a new key: it warns again" || bad "after a new key"
rm /etc/xogta/keyring/kek-prior
: >/tmp/other-keys; n=$(ls estate-state/kr | wc -l); copy /holder/rsa.pem && bad "keys that open no row were copied" || { says "KEK 1 opens none of the rows" && [ "$(ls estate-state/kr | wc -l)" = "$n" ] && ok "keys that open no row: no copy, and it says why" || bad "keys that open no row"; }; rm /tmp/other-keys
: >/tmp/older-release; copy /holder/rsa.pem && says "rows: not checked: this release of the keyring cannot" && ok "a release that cannot check them: a copy, and it says so" || bad "an older release"; rm /tmp/older-release
for w in no-database cut silent; do : >/tmp/$w; copy /holder/rsa.pem && bad "a copy with $w" || { [ -z "$(ls estate-state/kr/*.new 2>/dev/null)" ] && ok "$w: no copy, and nothing half made stays" || bad "$w left something"; }; rm /tmp/$w; done
: >/tmp/silent; warned && says "did not say which keys it has" && ok "a host that does not answer verify is no host without a copy" || bad "verify of a silent host"; rm /tmp/silent
copy /holder/other.pem "$(print_of /holder/rsa.pem)" && bad "a certificate that is another's" || { says "It may be another's certificate" && ! says "$(print_of /holder/other.pem | tr -d : | tr A-F a-f)" && ok "another certificate under the same name is refused by its fingerprint" || bad "another's certificate"; }
estate backup-keys keyring --for /holder/rsa.pem && bad "a certificate without its fingerprint" || { says "openssl x509 -noout -fingerprint -sha256 -in rsa.pem" && ok "without a fingerprint it asks for it" || bad "without a fingerprint"; }
for w in "signs is not for encryption" "host was signed by this estate" "hostkey has the key of estate-state/kr/host.crt\|has the key of ./estate-state/kr/host.crt" "weak has an RSA key of 2048 bits" "old has expired\|old.pem is no certificate" "none is no certificate"; do c=${w%% *}; copy /holder/$c.pem "x$(print_of /holder/$c.pem)" && bad "a wrong fingerprint"; copy /holder/$c.pem && bad "a certificate that is no good: $w" || { grep -q "$c.pem ${w#* }\|${w#*|}" /tmp/out && ok "refused: $c.pem" || bad "why $c.pem is refused"; }; done
# Where its keys are cannot be told: no copy, and why.
C=/etc/xogta/keyring/kms/active/current; n=$(ls estate-state/kr | wc -l)
none_made() { copy /holder/rsa.pem && { bad "$1: a copy was made"; return; }; says "$2" && [ "$(ls estate-state/kr | wc -l)" = "$n" ] && warned && says "cannot be told: .*$2" && ok "no copy, and why, also from verify: $1" || bad "$1"; }
: >/etc/xogta/keyring-kms.env; none_made "a KMS, and no key set" "no whole key set"; mkdir -p $C; echo {} >$C/set.json; : >$C/operational.1; none_made "a key set without the restricted KEK" "no whole key set"
rm /etc/xogta/keyring-kms.env; none_made "a key set, and nothing that uses it" "nothing that says whether the vault uses it"
: >/etc/xogta/keyring-kms.env; : >$C/restricted.1; mkdir -p /run/xogta/key-custody-keyring; none_made "keys that are being moved" "key-custody keyring clear"; rm -r /run/xogta/key-custody-keyring
: >/etc/xogta/restoring-keyring; none_made "keys that are being restored" "being restored"; rm /etc/xogta/restoring-keyring; : >/etc/xogta/keyring/kms/forgetting; none_made "a forget that was cut short" "keyring forget"; rm /etc/xogta/keyring/kms/forgetting
copy /holder/rsa.pem && says "in a KMS, so there is nothing to copy here" && warned && says "these copies, made before, open the vault without it: keys-keyring-" && ok "in a KMS there is nothing to copy, and the copies made before are named" || bad "keys in a KMS"
estate backup-keys keyring --opened "$word" && says "opens the vault without it, until a KEK is added" && ok "  by --opened too" || bad "--opened with keys in a KMS"
mv estate-state/kr/keys-keyring.copies /tmp/copies; warned && [ ! -s /tmp/out ] && ok "  and with no copy verify is quiet" || bad "keys in a KMS, and no copy"; mv /tmp/copies estate-state/kr/keys-keyring.copies
rm -r /etc/xogta/keyring-kms.env /etc/xogta/keyring/kms; mv /etc/xogta/keyring/kek-restricted /tmp/r; none_made "one KEK of the two" "does not have both KEKs"; mv /tmp/r /etc/xogta/keyring/kek-restricted
# A copy whose keys the vault does not use any more.
estate backup-keys keyring --opened "$word" && says "a key by now that this copy lacks" && ok "a copy that lacks a newer key says so" || bad "a copy that lacks a key"
cp -p /etc/xogta/keyring/kek-restricted /tmp/r; hex >/tmp/r2; cat /tmp/r2 >/etc/xogta/keyring/kek-restricted
estate backup-keys keyring --opened "$word" && says "it has no key that the vault uses now" && warned && says "has no key that the vault uses now. It would not bring this vault back" && ok "one with none of the vault's keys says so, also in verify" || bad "a copy with no key in use"
cat /tmp/r >/etc/xogta/keyring/kek-restricted
copy /holder/rsa.pem; new=$(sh /estate/estate.sh backup-keys --verify "$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1)" --key /holder/rsa.key | sed -n 's/^  word //p'); estate backup-keys keyring --opened "$new" && says "it has every key that the vault uses now" && ok "and one with all of them says that" || bad "a copy with every key"
# The keys that were looked at are the ones in the copy.
cp -p /etc/xogta/keyring/kek /tmp/k; echo "openssl rand -hex 32 >/tmp/k2; cat /tmp/k2 >/etc/xogta/keyring/kek" >/tmp/at-check
copy /holder/rsa.pem; rm /tmp/at-check; openssl cms -decrypt -binary -inform DER -in "$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1)" -inkey /holder/rsa.key 2>/dev/null | tar -xOf - etc/xogta/keyring/kek >/tmp/copied
! cmp -s /tmp/k /etc/xogta/keyring/kek && cmp -s /tmp/k /tmp/copied && ok "the copy is of the keys that were looked at" || bad "a copy of other keys"; cat /tmp/k >/etc/xogta/keyring/kek
# Killed while it packs: nothing in the clear stays, and what a kill -9 leaves is named.
mv /usr/local/bin/psql /tmp/psql; printf '#!/bin/sh\nsleep 3; cat /tmp/vault-id\n' >/usr/local/bin/psql; chmod +x /usr/local/bin/psql
printf '#!/bin/sh\ncase "$*" in "base64 -in"* ) ls -d /run/xogta-keys.* >/tmp/clear; echo $PPID >/tmp/packs; sleep 5 ;; esac\nexec /usr/bin/openssl "$@"\n' >/usr/local/bin/openssl; chmod +x /usr/local/bin/openssl
for sig in HUP TERM INT; do rm -f /tmp/packs; copy /holder/rsa.pem & until [ -e /tmp/packs ]; do sleep 0.1; done; [ -s /tmp/clear ] || bad "the test did not see it at work"; kill -$sig "$(cat /tmp/packs)"; wait; [ -z "$(ls -d /run/xogta-keys.* 2>/dev/null)" ] && ok "a $sig while it packs leaves nothing in the clear" || bad "a $sig left $(ls -d /run/xogta-keys.*)"; done
rm /usr/local/bin/openssl; mv /tmp/psql /usr/local/bin/psql
mkdir /run/xogta-keys.dead; warned && says "keys in the clear in /run/xogta-keys.dead" && ok "  and verify names what a kill -9 left" || bad "verify with a directory that was left"; rm -r /run/xogta-keys.dead
# The way back, with the command that docs/ESTATE.md has, on the host.
copy /holder/ec.pem; cp "$(ls -t estate-state/kr/keys-keyring-*.cms | head -n 1)" /holder/kept.cms; cp -a /etc/xogta /tmp/was
word=$(sh /estate/estate.sh backup-keys --verify /holder/kept.cms --key /holder/ec.key | sed -n 's/^  word //p'); export word
back=$(sed -n 's/^    \(sh estate.sh backup-keys --restore .*\)/\1/p' /ESTATE.md | sed -e 's/keys-keyring-<time>.cms/kept.cms/' -e 's/holder.key/ec.key/' -e 's/<word>/$word/'); [ -n "$back" ] || bad "docs/ESTATE.md has no command for the way back"
mkdir -p /opt/xogta/keyring/current/role; cp /estate/lib.sh /opt/xogta/keyring/current/role/ # as installed there
restore() { (cd /holder && cp /estate/estate.sh . && sh -c "$back ${MORE:-}") >/tmp/out 2>&1; }
kept() { diff -r /tmp/now /etc/xogta >/dev/null; }
# refused <what> <words>: and nothing there is changed, nor left in the clear.
refused() { rm -rf /tmp/now; cp -a /etc/xogta /tmp/now; if restore; then bad "$1: it was put back"; else says "$2" && kept && [ -z "$(ls -d /run/xogta-keys.* 2>/dev/null)" ] && ok "not put back: $1" || bad "$1"; fi; }
refused "over the keys that are there" "kek is there"
mv /etc/xogta/keyring/kek /tmp/k; refused "over one KEK of the two" "kek-restricted is there"; rm -f /etc/xogta/keyring/kek*; mkdir -p /etc/xogta/keyring/kms; refused "beside a key set" "kms is there"; rmdir /etc/xogta/keyring/kms
echo 22222222-2222-3333-4444-555555555555 >/tmp/vault-id; refused "of another vault" "this database is of the vault 2222"; echo 11111111-2222-3333-4444-555555555555 >/tmp/vault-id
: >/tmp/no-database; refused "when the database does not say which vault it is" "not known. Bring it up first"; rm /tmp/no-database
: >/tmp/other-keys; refused "keys that do not open the rows" "do not open the rows of this vault"; rm /tmp/other-keys
# Copies that are not what was made: changed, short, or with something else in them.
mv /holder/kept.cms /holder/good.cms; openssl cms -decrypt -binary -inform DER -in /holder/good.cms -inkey /holder/ec.key -out /tmp/good.tar
evil() { openssl cms -encrypt -binary -aes-256-gcm -outform DER -in "$1" -out /holder/kept.cms /holder/ec.pem; }
python3 -c 'import sys; b = bytearray(open("/holder/good.cms", "rb").read()); b[-300] ^= 1; open("/holder/kept.cms", "wb").write(b)'; refused "a copy that was changed" "does not open with that key, or was changed"
head -c 4000 /holder/good.cms >/holder/kept.cms; refused "one cut short" "does not open with that key, or was changed"
python3 - <<'PY'
import hashlib, io, re, tarfile
def made(name, extra=None, drop=None, edit=None, to=None, word=None):
    old = tarfile.open("/tmp/good.tar"); new = tarfile.open(name, "w")
    for m in old.getmembers():
        if m.name == drop: continue
        data = old.extractfile(m).read() if m.isfile() else b""
        if m.name == edit: data = to or b"0" * 64 + b"\n"; m.size = len(data)
        if m.name == "LIST" and to: # by somebody who also writes the list
            data = re.sub(rb"[0-9a-f]{64}(  " + edit.encode() + rb")\n", hashlib.sha256(to).hexdigest().encode() + rb"\1\n", data); m.size = len(data)
        if m.name == "LIST" and word: data = re.sub(rb"word [0-9a-f]+", b"word " + word.encode(), data); m.size = len(data)
        new.addfile(m, io.BytesIO(data))
    if extra:
        i = tarfile.TarInfo(extra[0]); i.type = extra[1]; i.linkname = "/etc/passwd"; i.size = 4 if extra[1] == tarfile.REGTYPE else 0
        new.addfile(i, io.BytesIO(b"evil"))
    new.close()
made("/tmp/e1", ("etc/cron.d/x", tarfile.REGTYPE)); made("/tmp/e2", ("etc/xogta/../../tmp/x", tarfile.REGTYPE)); made("/tmp/e3", ("etc/xogta/keyring/kek-prior", tarfile.SYMTYPE))
made("/tmp/e7", edit="etc/xogta/keyring.env", to=b"X=$(touch /tmp/ran)\n"); made("/tmp/e8", edit="etc/xogta/keyring.env", to=b"A='x' touch /tmp/ran\n"); made("/tmp/e9", word="00" * 16)
made("/tmp/e4", drop="etc/xogta/keyring/kek"); made("/tmp/e5", edit="etc/xogta/keyring/kek"); made("/tmp/e6", drop="LIST")
PY
n=0; for w in "is not a file of a keyring" "is not a file of a keyring" "is not a file of a keyring" "does not have the files that its list names" "is not what the list says" "has no list" "a shell reads it" "a shell reads it" "the word in it is another"; do n=$((n + 1)); evil /tmp/e$n; refused "made for the holder by somebody else ($n: $w)" "$w"; done
[ ! -e /tmp/ran ] || bad "something in a copy was run"
mv /holder/good.cms /holder/kept.cms; w=$word; word=0123456789abcdef0123456789abcdef; refused "with the word of another copy" "the word in it is another"; word=0123; refused "with a word that is none" "32 letters and digits"; word=$w
mv /etc/xogta/keyring/dsn /tmp/dsn; refused "with no database settings but those of the copy" "those in the copy name localhost:5432"
MORE="--database attacker:5432"; refused "  at another address" "those in the copy name localhost:5432"; MORE=""
mv /opt/xogta/keyring/current/bin/artio-keyringd /tmp/bin; MORE="--database localhost:5432"; refused "on a host without the keyring's program" "this host has no keyring"; mv /tmp/bin /opt/xogta/keyring/current/bin/artio-keyringd
# Cut after each file in turn, and run again.
mv /usr/bin/sync /tmp/sync; cat /dev/null >/tmp/cuts
printf '#!/bin/sh\ncase "$*" in /etc/xogta/keyring | /etc/xogta ) n=$(cat /tmp/left 2>/dev/null || echo 99); n=$((n - 1)); echo $n >/tmp/left; [ $n -gt 0 ] || { kill -KILL $PPID; sleep 1; } ;; esac\nexec /tmp/sync "$@"\n' >/usr/local/bin/sync; chmod +x /usr/local/bin/sync
for c in 1 2 3 4 5; do
	rm -rf /etc/xogta/keyring /etc/xogta/keyring*.env; echo $c >/tmp/left; restore && bad "it was not cut ($c)"; echo 99 >/tmp/left
	[ ! -e /etc/xogta/keyring/kek ] && [ ! -e /etc/xogta/restoring-keys ] || { warned; says "restore was cut short" || bad "verify after a cut ($c)"; }
	restore && cmp -s /tmp/was/keyring/kek /etc/xogta/keyring/kek && cmp -s /tmp/was/keyring/kek-restricted /etc/xogta/keyring/kek-restricted && cmp -s /tmp/was/keyring/dsn /etc/xogta/keyring/dsn && [ ! -e /etc/xogta/restoring-keys ] && ok "cut after file $((c - 1)): run again, it goes on to the end" || bad "cut ($c)"
	rm -rf /run/xogta-keys.*
done
rm /usr/local/bin/sync; mv /tmp/sync /usr/bin/sync
echo 1 >/etc/xogta/restoring-keys; hex >/tmp/k2; cat /tmp/k2 >/etc/xogta/keyring/kek; refused "after a cut, over a KEK that is not the copy's" "kek is there"; rm /etc/xogta/restoring-keys
rm -f /etc/xogta/keyring/kek* /etc/xogta/keyring.env; MORE=""; word=$(printf %s "$w" | sha256sum | cut -d' ' -f1); restore && cmp -s /tmp/was/keyring/kek /etc/xogta/keyring/kek && ok "with the digest, when the word is lost" || bad "with the digest"; word=$w; rm -f /etc/xogta/keyring/kek*
cp /etc/xogta/keyring/dsn /tmp/d; echo "echo postgres://keyvault_app:x@elsewhere:5432/keyring >/etc/xogta/keyring/dsn" >/tmp/at-asked; restore; rm /tmp/at-asked
grep -q elsewhere /etc/xogta/keyring/dsn && grep -q @localhost:5432/ /tmp/dsn-used && ok "both questions go to one database" || bad "two databases were asked: $(cat /tmp/dsn-used)"
cat /tmp/d >/etc/xogta/keyring/dsn; rm -f /etc/xogta/keyring/kek* /etc/xogta/keyring/api-token; echo mine >/etc/xogta/keyring.env
restore && [ "$(stat -c '%U %a' /etc/xogta/keyring/kek)" = "keyvault 400" ] && cmp /tmp/was/keyring/kek /etc/xogta/keyring/kek && cmp /tmp/was/keyring/kek-restricted /etc/xogta/keyring/kek-restricted && cmp /tmp/was/keyring/api-token /etc/xogta/keyring/api-token && [ "$(cat /etc/xogta/keyring.env)" = mine ] && says "keyring.env is there, and stays" && says "was version 3" && [ -z "$(ls -d /run/xogta-keys.* 2>/dev/null)" ] && ok "with every key lost: the keys are put back, and what is there stays" || { ls -la /etc/xogta/keyring >>/tmp/out; bad "putting the keys back"; }
[ "$fails" = 0 ]
