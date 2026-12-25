#!/usr/bin/env bash
# The estate's two vaults, each with its standby, installed in containers that
# run systemd, and their keys moved into a real HashiCorp Vault Transit.
#
#   XOGTA_VERSION=0.0.1 XOGTA_ROLES="keyring custody standby" \
#     XOGTA_TARGETS=linux/$(go env GOARCH) sh release/estate/package-estate.sh /tmp/dist
#   release/estate/test/key-custody-estate.sh /tmp/dist 0.0.1     # KEEP=1 keeps the containers
#
# It takes about 30 minutes, 5 GB of memory and 4 GB of disk, and removes what it
# made. Not run in CI, which has no release to install; rehearse-lxd.sh
# rehearses the rest of the estate. What it checks:
#
#   a vault on files fails over, and an install over a failed-over one leaves the
#     promoted database as it is
#   an install makes no key where there were some: a KEK, a KV entry or the file
#     that names the KMS is missing
#   move, check, back and forget; that a move with an identity that may not open
#     the keys leaves the vault on the ones it had, and that nothing is destroyed
#     while a wrapped key is missing, changed or not all there is
#   an install over it keeps the keys where they are
#   with the KMS down: a failover, a lost primary host, rejoin and a failback, all
#     with the process that held the keys before; new keys and tokens after them;
#     and a restart of both vault hosts, which come up when the KMS does
#   each vault host lost and replaced: restored from what the operator keeps, on
#     the database that was promoted, and failed back to
# shellcheck disable=SC2016 # what is sent to a host expands there
set -euo pipefail
cd "$(dirname "$0")/.."
DIST=$(cd "${1:?usage: $0 <dist dir> <version>}" && pwd) VERSION=${2:?usage: $0 <dist dir> <version>}
N=artio-estate-keys-test NET=${NET:-172.30.7}
W=$(mktemp -d)
down() {
	docker rm -f -v "$N-kr" "$N-kr-sb" "$N-cu" "$N-cu-sb" "$N-op" "$N-kms" >/dev/null 2>&1 || true
	docker network rm "$N" >/dev/null 2>&1 || true
}
# KEEP=1 leaves the containers, to look at a failure.
trap '[ -n "${KEEP:-}" ] || down; rm -r "${W:?}"' EXIT
say() { printf '\n== %s\n' "$*"; }
ok() { echo "ok   $*"; }
die() { echo "FAIL $*" >&2; exit 1; }
on() { docker exec -i "$N-$1" bash -c "$2"; }
estate() { docker exec -i -e ONLY -w /work "$N-op" sh estate.sh "$@" >"$W/out" 2>&1; }
export ONLY
must() { estate "$@" || { { grep -n "error\|waiting for\|warning" "$W/out"; tail -n 25 "$W/out"; } >&2; die "estate.sh $*"; }
	# Every rebuilt cluster leaves the one it replaced beside it.
	case $1 in promote | rejoin | install )
		for b in kr kr-sb cu cu-sb; do on "$b" 'rm -rf /srv/pg/postgresql/*/*.stale-*' 2>/dev/null || true; done ;;
	esac
}

box() { # box <name> <last octet>
	docker run -d --name "$N-$1" --hostname "$1" --privileged --cgroupns=private --ulimit memlock=-1 --shm-size=256m \
		--tmpfs /run --tmpfs /run/lock --network "$N" --ip "$NET.$2" -m 1500m "$N-box" >/dev/null
}

say "four hosts, an operator and a KMS"
down
# Full, Docker's disk stops every other container on it as well.
free=$(docker run --rm ubuntu:24.04 df -m / | awk 'NR == 2 { print $4 }')
[ "$free" -ge 10000 ] || die "Docker has $free MB of disk left; this uses up to 4000 and leaves the rest alone, so it asks for 10000"
docker build -q -t "$N-box" - >/dev/null <<'BOX'
FROM ubuntu:24.04
RUN apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends \
  systemd systemd-sysv dbus openssh-server openssh-client openssl ca-certificates curl iproute2 procps kmod jq python3 && \
  systemctl mask systemd-udevd.service systemd-udev-trigger.service console-getty.service systemd-networkd.service \
  systemd-resolved.service >/dev/null && mkdir -p /root/.ssh
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
BOX
docker network create --subnet "$NET.0/24" "$N" >/dev/null
i=11; for b in kr kr-sb cu cu-sb op; do box "$b" "$i"; i=$((i + 1)); done
docker run -d --name "$N-kms" --cap-add IPC_LOCK --network "$N" --ip "$NET.20" -e VAULT_DEV_ROOT_TOKEN_ID=root-of-this-test \
	hashicorp/vault@sha256:dfa48c2fa2b0099ccb47681ec5c4804bf5aec9d6879ecfee07ad4b92a5427ad6 \
	server -dev -dev-tls -dev-tls-cert-dir=/tmp "-dev-tls-san=$NET.20" -dev-tls-san=127.0.0.1 -dev-listen-address=0.0.0.0:8200 >/dev/null
for _ in $(seq 1 60); do on op 'systemctl is-system-running --wait' >/dev/null 2>&1 && break; sleep 1; done
on op 'ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519; mkdir -p /work/dist-estate'
key=$(on op 'cat /root/.ssh/id_ed25519.pub')
for b in kr kr-sb cu cu-sb; do on "$b" "echo '$key' >/root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; systemctl enable --now ssh >/dev/null 2>&1"; done
docker cp -q estate.sh "$N-op:/work/estate.sh"
tar -C "$DIST" -cf - install.sh "$VERSION" | docker exec -i "$N-op" tar -C /work/dist-estate -xf -
arch=$(basename "$(ls "$DIST/$VERSION"/xogta-keyring-*.tar.gz)" .tar.gz); arch=${arch##*-}
docker exec -i "$N-op" sh -c 'cat >/work/estate.inventory' <<INV
ESTATE_NAME=t
VERSION=$VERSION
ARCH=$arch
TRANSPORT=vlan
PRIVATE_CIDR=$NET.0/24
HOSTS="
kr     keyring  $NET.11 $NET.11
kr-sb  standby  $NET.12 $NET.12 STANDBY_OF=keyring
cu     custody  $NET.13 $NET.13
cu-sb  standby  $NET.14 $NET.14 STANDBY_OF=custody
"
INV
must init; must push; must install
on kr 'f=/etc/xogta/keyring/restricted-capability; umask 077; openssl rand -hex 32 >$f; chown keyvault: $f; chmod 0400 $f
  echo "ARTIO_KEYRING_RESTRICTED_CAPABILITY_FILE=$f" >>/etc/xogta/keyring.env; systemctl restart xogta-artio-keyringd'

# What the two vaults are asked, on their own hosts, with this estate's
# certificates and credentials.
cat >"$W/kr.sh" <<'KR'
set -a; . /etc/xogta/keyring-operator.env; set +a
body=$2
curl -s --cacert "$ARTIO_KEYRING_CA" --cert "$ARTIO_KEYRING_CLIENT_CERT" --key "$ARTIO_KEYRING_CLIENT_KEY" -H content-type:application/json \
  -H "authorization: Bearer $(cat "$ARTIO_KEYRING_API_TOKEN_FILE")" -H "x-restricted-capability: $(cat /etc/xogta/keyring/restricted-capability)" \
  "$ARTIO_KEYRING_URI/v1/$1" -d "$body"
KR
cat >"$W/cu.sh" <<'CU'
. /etc/xogta/estate.conf
T=/etc/xogta/tls
curl -s --cacert $T/ca.pem --cert $T/host.crt --key $T/host.key -H content-type:application/json \
  -H "authorization: Bearer $(jq -r 'keys[0]' /etc/xogta/custody/gw-principals.json)" "https://$THIS_BIND_IP:8443/v1/$1" -d "$2"
CU
docker cp -q "$W/kr.sh" "$N-kr:/root/ask.sh"; docker cp -q "$W/cu.sh" "$N-cu:/root/ask.sh"
ask() { docker exec -i "$N-$1" bash /root/ask.sh "$2" "$3"; }
seal() { ask kr encrypt "{\"dataset\":\"d\",\"subjects\":[\"$1\"],\"values\":[\"$2\"]${3:-}}" | jq -r '.values[0] // empty'; }
opens() { # opens <subject> <sealed> <value> <when>
	local body="{\"subjects\":[\"$1\"],\"values\":[\"$2\"]}" got
	got=$(ask kr decrypt "$body" | jq -r '.values[0] // empty') || true
	[ "$got" = "$3" ] || die "$1 does not open: $4"
}
CARDS='{"pans":["4000000000000002","4111111111111111"]}'
known() { [ "$(ask cu lookup "$CARDS" | jq -c .tokens)" = "$TOKENS" ] || die "a card has another token, or none: $1"; }
settled() { # after a restart: until both answer, whatever they answer
	for _ in $(seq 1 60); do [ -z "$(ask cu lookup "$CARDS" | jq -c '.tokens // empty')" ] || [ -z "$(ask kr decrypt '{"subjects":["customer:0"],"values":["x"]}')" ] || return 0; sleep 1; done; }
all_there() { opens customer:1 "$A" first "$1"; known "$1"; ok "$1: every value opens and every card has its token"; }
new_ones() { # new_ones <n> <when>
	local v; v=$(seal "customer:$1" new ',"retention_class":"aml"'); [ -n "$v" ] || die "no new key: $2"
	opens "customer:$1" "$v" new "$2"
	v="{\"pans\":[\"$(card "$1")\"]}"
	[ "$(ask cu tokenize "$v" | jq -r '.tokens | length')" = 1 ] || die "no new token: $2"
	ok "$2: a new subject, held under a retention class, and a new card"
}
card() { python3 -c "
b='4%014d' % $1; s=sum((d*2-9 if d>4 else d*2) if i%2==0 else d for i,d in enumerate(map(int, reversed(b)))); print(b+str((10-s%10)%10))"; }
pids() { on kr 'systemctl show xogta-artio-keyringd -p MainPID --value'; on cu 'systemctl show xogta-tok-vaultsvc xogta-tok-hmacsvc -p MainPID --value'; }
for _ in $(seq 1 30); do A=$(seal customer:1 first ',"retention_class":"aml"'); [ -z "$A" ] || break; sleep 1; done
TOKENS=$(ask cu tokenize "$CARDS" | jq -c .tokens)
all_there "installed on files"
P=$(pids); must promote keyring; must promote custody
[ "$P" = "$(pids)" ] || die "a failover restarted a process that holds a key"
new_ones 2 "after a failover on files"
ONLY="kr kr-sb cu cu-sb" must install # one after a failover, all four hosts
all_there "after an install over a failed-over estate"
must promote keyring; must promote custody
all_there "after failing back"

say "no key is made where there were some"
refuses() { # refuses <what> <words> <estate.sh argument>...
	local what=$1 words=$2; shift 2
	if estate "$@"; then die "$what: it went through"; fi
	grep -q -- "$words" "$W/out" || { tail -n 25 "$W/out" >&2; die "$what: refused without saying '$words'"; }
	ok "refused: $what"
}
on kr 'mkdir /root/k; mv /etc/xogta/keyring/kek /etc/xogta/keyring/kek-restricted /root/k; mv /etc/xogta/keyring.env /root/k'
ONLY=kr refuses "an install with its KEKs gone and rows in the database" "No KEK was made" install
on kr 'ls /etc/xogta/keyring/kek* 2>/dev/null' && die "a KEK was made"
on kr 'mv /root/k/kek* /etc/xogta/keyring/; mv /root/k/keyring.env /etc/xogta/; systemctl restart xogta-artio-keyringd'
# A Vault without the keys, as a host whose /var/lib/vault was lost has.
on cu 'systemctl stop vault; mkdir /root/v; cp -a /var/lib/vault /root/v/; rm -rf /var/lib/vault/*; systemctl start vault'
docker exec "$N-op" cp /work/estate-state/cu/vault-operator.env /root/vault-operator.env
ONLY=cu refuses "an install with an empty Vault and cards in the database" "Restore /var/lib/vault" install
on cu 'systemctl stop vault; rm -rf /var/lib/vault; mv /root/v/vault /var/lib/vault; systemctl start vault'
docker exec "$N-op" cp /root/vault-operator.env /work/estate-state/cu/vault-operator.env
ONLY="kr cu" must install
all_there "with what was lost put back"

say "the KMS, and who may do what in it"
vk() { docker exec -i -e VAULT_ADDR=https://127.0.0.1:8200 -e VAULT_CACERT=/tmp/vault-ca.pem -e VAULT_TOKEN=root-of-this-test "$N-kms" vault "$@"; }
vk auth enable approle >/dev/null; vk secrets enable transit >/dev/null
for k in kr-op kr-res cu-index cu-dek; do vk write -f "transit/keys/$k" >/dev/null; done
identity() { # identity <name> <encrypt|decrypt>/<key>...: $KMS_DIR/<name>
	local who=$1 g; shift
	for g in "$@"; do echo "path \"transit/$g\" { capabilities = [\"update\"] }"; done | vk policy write "$who" - >/dev/null
	vk write "auth/approle/role/$who" token_policies="$who" token_ttl=1m >/dev/null
	on op "mkdir -p -m 0700 /work/estate-kms/$who"
	printf '# %s\nVAULT_ADDR=https://%s.20:8200\nVAULT_CACERT=@ca.pem\nVAULT_ROLE_ID=%s\nVAULT_SECRET_ID_FILE=@secret-id\n' "$who" "$NET" \
		"$(vk read -field=role_id "auth/approle/role/$who/role-id")" | on op "cat >/work/estate-kms/$who/kms.env"
	vk write -f -field=secret_id "auth/approle/role/$who/secret-id" | on op "cat >/work/estate-kms/$who/secret-id"
	docker exec "$N-kms" cat /tmp/vault-ca.pem | on op "cat >/work/estate-kms/$who/ca.pem"
}
identity keyring decrypt/kr-op # not the restricted KEK's: a mistake to find
identity custody-hmac decrypt/cu-index
identity custody-vault decrypt/cu-dek
identity custody-rotate decrypt/cu-index decrypt/cu-dek
identity custodian encrypt/kr-op encrypt/kr-res encrypt/cu-index encrypt/cu-dek
on op 'cat >>/work/estate.inventory' <<'INV'
KEY_CUSTODY=vault-transit
KMS_KEY_KEYRING=transit/kr-op
KMS_KEY_KEYRING_RESTRICTED=transit/kr-res
KMS_KEY_CUSTODY_INDEX=transit/cu-index
KMS_KEY_CUSTODY_DEK=transit/cu-dek
INV
must init; must push

say "move"
if estate key-custody keyring move; then die "moved with an identity that may not open the restricted KEK"; fi
grep -q "it was not touched and stays on its files" "$W/out" || { tail -n 20 "$W/out"; die "the move did not stop before the vault"; }
all_there "after a move that failed"
echo 'path "transit/decrypt/kr-op" { capabilities = ["update"] }
path "transit/decrypt/kr-res" { capabilities = ["update"] }' | vk policy write keyring - >/dev/null
for v in keyring custody; do
	must key-custody "$v" move; must key-custody "$v" back
done
on kr '! ls -d /etc/xogta/kms/keyring /etc/xogta/kms.pushed/keyring /etc/xogta/keyring/kms 2>/dev/null' || die "back left the identity or the wrapped KEKs on kr"
on cu '! ls -d /etc/xogta/kms/custody-* /etc/xogta/kms.pushed/custody-* /etc/xogta/custody/keys 2>/dev/null' || die "back left an identity or the wrapped keys on cu"
all_there "moved, and back"
must push
for v in keyring custody; do must key-custody "$v" move; must key-custody "$v" check; done
on kr 'mv /etc/xogta/keyring/kms/kek /root/kek.wrapped'
refuses "forget, with a wrapped KEK gone" "the wrapped ones" key-custody keyring forget
on kr 'cp -p /etc/xogta/keyring/kms/kek-restricted /etc/xogta/keyring/kms/kek'
refuses "forget, with another KEK in its place" "wrapped for something else" key-custody keyring forget
on kr 'mv -f /root/kek.wrapped /etc/xogta/keyring/kms/kek; test -s /etc/xogta/keyring/kek' || die "a hex KEK is gone"
on cu 'cp -p /etc/xogta/custody/keys/dek.1 /root/dek.1; cp -p /etc/xogta/custody/keys/k_index.1 /root/x; sed -i "s/k_index/dek/" /root/x; cat /root/x >/etc/xogta/custody/keys/dek.1'
refuses "forget, with another DEK in its place" "opening dek v1" key-custody custody forget
on cu 'cat /root/dek.1 >/etc/xogta/custody/keys/dek.1; mv /etc/xogta/custody/keys/k_index.1 /root/k_index.1'
refuses "forget, with a wrapped k_index gone" "the wrapped ones are" key-custody custody forget
on cu 'mv /root/k_index.1 /etc/xogta/custody/keys/'
for v in keyring custody; do
	must key-custody "$v" forget
	on op 'cat /work/estate-state/fence-audit.log' | grep -q "key-custody $v forget" || die "the operator's log has no $v forget"
done
on kr '! ls /etc/xogta/keyring/kek* 2>/dev/null && ! ls /run/xogta/kms-* 2>/dev/null' || die "a hex KEK or a lent identity is left on kr"
on cu '! ls /run/xogta/kms-* 2>/dev/null' || die "a lent identity is left on cu"
if estate key-custody custody back; then die "went back to keys that were deleted"; fi
must verify
all_there "after move and forget"; new_ones 3 "after move and forget"
[ "$(on cu "su postgres -c \"psql -d tokenization -qtAc \\\"SELECT bool_or(has_table_privilege('tok_app', t, 'INSERT, UPDATE, DELETE')) FROM unnest(ARRAY['custody_vault','index_key_check']) t\\\"\"")" = f ] ||
	die "the services' role may write which vault this is"
on kr 'mv /etc/xogta/keyring-kms.env /root/'; on cu 'mv /etc/xogta/custody-kms-hmac.env /root/'
ONLY=kr refuses "an install without the file that names the KMS, for the keyring" "No KEK was made" install
ONLY=cu refuses "the same for custody" "is missing. Restore it" install
on kr 'ls /etc/xogta/keyring/kek* 2>/dev/null' && die "a KEK was made"
on kr 'mv /root/keyring-kms.env /etc/xogta/'; on cu 'mv /root/custody-kms-hmac.env /etc/xogta/'
must push # and no install: what runs must still start
on kr 'systemctl restart xogta-artio-keyringd'; on cu 'systemctl restart xogta-tok-hmacsvc xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway'; settled
must install # all four hosts
all_there "after an install over it"
# An inventory that names another KMS is no move to it.
on op 'cp -a /work/estate-kms /root/kms-before; sed -i "s#^VAULT_ADDR=.*#VAULT_ADDR=https://127.0.0.9:8200#" /work/estate-kms/keyring/kms.env /work/estate-kms/custody-hmac/kms.env /work/estate-kms/custody-vault/kms.env'
must push; ONLY="kr cu" must install
[ "$(grep -c 'does not open its keys now' "$W/out")" = 3 ] || die "an identity for another KMS was taken without a word"
on kr 'systemctl restart xogta-artio-keyringd'; on cu 'systemctl restart xogta-tok-hmacsvc xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway'; settled
all_there "with another KMS in the inventory, and restarted"
on op 'rm -r /work/estate-kms; mv /root/kms-before /work/estate-kms'
# A renewed identity opens them, and is taken.
for who in keyring custody-hmac custody-vault; do vk write -f -field=secret_id "auth/approle/role/$who/secret-id" | on op "cat >/work/estate-kms/$who/secret-id"; done
must push; must install
! grep -q 'does not open its keys now' "$W/out" || die "a renewed identity was not taken"
[ "$(on kr 'cat /etc/xogta/kms/keyring/secret-id')$(on cu 'cat /etc/xogta/kms/custody-hmac/secret-id /etc/xogta/kms/custody-vault/secret-id')" = "$(on op 'cd /work/estate-kms; cat keyring/secret-id custody-hmac/secret-id custody-vault/secret-id')" ] || die "the hosts do not have the renewed identities"
all_there "with renewed identities"

say "the KMS down"
docker pause "$N-kms" >/dev/null
P=$(pids)
must promote keyring; must promote custody
all_there "after a failover"; new_ones 4 "after a failover"
docker stop -t 3 "$N-kr-sb" >/dev/null # the primary's host is lost
must promote keyring --old-primary-is-down=powered-off
all_there "after losing the primary's host"
docker start "$N-kr-sb" >/dev/null; sleep 8
must rejoin keyring; must promote custody
all_there "after rejoin and failback"; new_ones 5 "after rejoin and failback"
[ "$P" = "$(pids)" ] || die "a process that holds a key was restarted: $P became $(pids)"
ok "the three processes that hold a key are the ones that were there"
docker restart -t 5 "$N-kr" "$N-cu" >/dev/null
sleep 90
for u in kr:xogta-artio-keyringd cu:xogta-tok-hmacsvc; do
	on "${u%%:*}" "journalctl -b -u ${u#*:} -o cat --no-pager | grep -c 'the KMS did not answer' >/dev/null" || die "${u#*:} is not waiting for the KMS"
done
if (opens customer:1 "$A" first x) 2>/dev/null; then die "the keyring serves without having been given its keys"; fi
ok "both hosts restarted: the services wait for the KMS, and serve nothing"
docker unpause "$N-kms" >/dev/null
for i in $(seq 1 120); do (opens customer:1 "$A" first x; known x) 2>/dev/null && break; sleep 1; done
all_there "both hosts restarted in the outage, ${i}s after it ended, without anyone"

say "each vault host lost, and replaced by an empty one"
lose() { # lose <host> <address> <vault>
	docker rm -f -v "$N-$1" >/dev/null
	must promote "$3" --old-primary-is-down=powered-off
	box "$1" "$2"
	for _ in $(seq 1 60); do on "$1" 'systemctl is-system-running --wait' >/dev/null 2>&1 && break; sleep 1; done
	on "$1" "echo '$key' >/root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; systemctl enable --now ssh >/dev/null 2>&1"
	docker exec "$N-op" sh -c "ssh-keygen -R $NET.$2 >/dev/null 2>&1; ssh -o StrictHostKeyChecking=accept-new root@$NET.$2 true"
	ONLY=$1 must push
	ONLY=$1 refuses "installing the replaced $1 as if it were new" "estate.sh restore $3" install
	refuses "and all of the estate" "estate.sh restore $3" install
	must restore "$3"
	ONLY=$1 must install
	refuses "restoring over it" "has a $3 already" restore "$3"
}
lose kr 11 keyring; docker cp -q "$W/kr.sh" "$N-kr:/root/ask.sh"
on kr 'f=/etc/xogta/keyring/restricted-capability; test -s $f' || die "the capability was not restored"
all_there "the keyring host replaced"
lose cu 13 custody; docker cp -q "$W/cu.sh" "$N-cu:/root/ask.sh"
all_there "the custody host replaced"; new_ones 6 "both hosts replaced"
must promote keyring; must promote custody
all_there "and failed back to them"; new_ones 7 "and failed back to them"
say "passed"
