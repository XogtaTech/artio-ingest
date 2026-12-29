#!/usr/bin/env bash
# The estate's two vaults, each with its standby, installed in containers that run systemd,
# and their keys moved into a real HashiCorp Vault Transit and from there to another. The
# steps of docs/ESTATE.md, "Keys in a KMS", are run as they stand there.
#
#   XOGTA_VERSION=0.0.1 XOGTA_ROLES="keyring custody standby" \
#     XOGTA_TARGETS=linux/$(go env GOARCH) XOGTA_APPROVER_TARGETS=linux/$(go env GOARCH) \
#     sh release/estate/package-estate.sh /tmp/dist
#   release/estate/test/key-custody-estate.sh /tmp/dist 0.0.1     # KEEP=1 keeps the containers
#
# It takes about 55 minutes, 5 GB of memory and 4 GB of disk, and removes what it made. PART=files, day, kms or outage runs a
# part of it, on hosts of its own: CI runs them side by side. day has the keyring's day, and before it an upgrade, when
# UPGRADE_FROM="<dist dir> <version>" names an earlier release: that directory has its estate.sh as well. outage goes the short way to the second KMS first.
# What it checks:
#
#   a vault on files fails over, and an install over a failed-over one leaves the
#     promoted database as it is
#   what the services only read is root's, after an upgrade too. Their accounts are at work in their directories
#     during that upgrade, and from then on to the end: nothing else changes, and nothing of root's
#     is theirs to read
#   an install makes no key where there were some: a KEK, a KV entry or the file
#     that puts the vault on its key set is missing
#   move, check, back and forget; that a move with a login that may not open the keys
#     leaves the vault on the ones it had, and that nothing is destroyed while the key set
#     is not whole
#   renewed logins; a new KEK, a new DEK, every card sealed again and the old DEK gone
#   a move to the second KMS with the approval of the first one's approver, back while the
#     second is down, and there again
#   with both down: a failover, a lost primary host, rejoin and a failback, all with the
#     process that held the keys before; and a restart of both vault hosts, which come up
#     when the KMS does
#   each vault host lost and replaced: restored from what the operator keeps, one through
#     the KMS in use and one through the previous one while the other is down
#   the first KMS retired, and gone
#   the keyring moved into a cloud's KMS, restarted on it, and back. The cloud is simulated:
#     CLOUDFAKE is the server, from artio-keyring:
#     (cd kms && CGO_ENABLED=0 GOOS=linux go test -c -o <file> ./kmstest/cloudfake)
# shellcheck disable=SC2016 # what is sent to a host expands there
set -euo pipefail
cd "$(dirname "$0")/.."
DOC=$(cd ../../docs && pwd)/ESTATE.md
DIST=$(cd "${1:?usage: $0 <dist dir> <version>}" && pwd) VERSION=${2:?usage: $0 <dist dir> <version>}
PARTS="files day kms outage"
case " $PARTS " in *" ${PART:=} "* ) ;; * ) [ -z "$PART" ] || { echo "PART is one of: $PARTS"; exit 1; } ;; esac
in_part() { [ -z "$PART" ] || [ "$PART" = "$1" ]; }
# Every part is a job, or it would not run.
if [ "${GITHUB_ACTIONS:-}" = true ]; then
	jobs=$(sed -n 's/^ *part: \[\(.*\)\] # key-custody-estate.sh$/\1/p' ../../.github/workflows/estate-kms.yml | tr -d ,)
	[ "$jobs" = "$PARTS" ] || { echo "the jobs in estate-kms.yml are not the parts of this test: $PARTS"; exit 1; }
fi
N=artio-estate-keys-test NET=${NET:-172.30.7}
W=$(mktemp -d)
down() {
	docker rm -f -v "$N-kr" "$N-kr-sb" "$N-cu" "$N-cu-sb" "$N-op" "$N-kms-a" "$N-kms-b" >/dev/null 2>&1 || true
	docker network rm "$N" >/dev/null 2>&1 || true
}
# KEEP=1 leaves the containers, to look at a failure.
trap '[ -n "${KEEP:-}" ] || down; rm -r "${W:?}"' EXIT
say() { printf '\n== %s (%d min)\n' "$*" $((SECONDS / 60)); }
ok() { echo "ok   $*"; }
die() { echo "FAIL $*" >&2; why >&2; exit 1; }
# quietly: in a subshell that asks whether something is so, and not that it must be.
quietly() { die() { exit 1; }; }
# why: what the hosts say, once, for a log that is all there is to go by.
why() {
	[ ! -e "$W/why" ] || return 0
	: >"$W/why"
	for f in out asked; do echo "-- the last $f"; tail -n 25 "$W/$f" 2>/dev/null | cut -c1-600 || true; done
	for b in kr cu; do
		echo "-- $b"
		on $b 'systemctl list-units "xogta-*" --all --plain --no-legend --no-pager | cut -c1-120
			for u in xogta-artio-keyringd xogta-tok-hmacsvc xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway; do journalctl -u $u -n 12 -o cat --no-pager 2>/dev/null | grep -v "^-- No entries" | cut -c1-500; done' || true
	done
	for b in kr kr-sb cu cu-sb; do
		on $b 'for p in 5432 5433; do su postgres -c "psql -p $p -d postgres -Atc \"SELECT inet_server_port(), current_setting(\$\$port\$\$), pg_is_in_recovery(), current_setting(\$\$synchronous_standby_names\$\$), (SELECT string_agg(application_name || state || sync_state, \$\$ \$\$) FROM pg_stat_replication)\"" 2>/dev/null; done' | sed "s/^/-- $b: /" || true
	done
} 2>&1
# Nothing here waits for ever: what takes longer than it can is ended, and says what it was.
limited() { # limited <seconds> <what> <docker exec's arguments up to the container> -- <command>...
	local most=$1 what=$2 rc=0; shift 2
	local where=(); while [ "$1" != -- ]; do where+=("$1"); shift; done; shift
	local at=${where[$((${#where[@]} - 1))]} mark=/run/ended.$RANDOM$RANDOM ended="" n=0
	docker exec -i "${where[@]}" bash -c 'timeout -k 10 "$@"; rc=$?; echo $rc >"$0"; exit $rc' "$mark" "$most" "$@" || rc=$?
	# When its stream breaks, docker exec ends at once, and with 0 while the command runs on.
	# What it ended with is what the command itself wrote down.
	if [ "$rc" = 0 ]; then
		until ended=$(docker exec "$at" sh -c 'cat "$0" && rm "$0"' "$mark" 2>/dev/null) && [ -n "$ended" ]; do
			[ "$n" != 0 ] || echo "docker's connection broke, and this runs on: $what" >&2
			n=$((n + 1)); [ "$n" -le "$most" ] || break; sleep 1
		done
		if [ "$n" = 0 ] || [ -n "${OUTPUT_IS_KEPT:-}" ]; then rc=${ended:-125}; else rc=125; fi
	fi
	case $rc in 124 | 137 ) echo "FAIL after $most seconds, the limit: $what" | tee -a "$W/out" >&2 ;; esac
	return $rc
}
on() { limited 600 "on $1: ${2:0:200}" "$N-$1" -- bash -c "$2"; }
# long: limited, with what it says kept where it runs until it has ended, and then in $W/out.
long() {
	local most=$1 what=$2 rc=0 keep=/tmp/said.$RANDOM$RANDOM; shift 2
	local where=(); while [ "$1" != -- ]; do where+=("$1"); shift; done; shift
	OUTPUT_IS_KEPT=yes limited "$most" "$what" "${where[@]}" -- bash -c 'exec "$@" >"$0" 2>&1' "$keep" "$@" || rc=$?
	docker exec "$N-op" sh -c 'cat "$0"; rm -f "$0"' "$keep" >"$W/out" 2>&1
	return $rc
}
estate() { long 1200 "estate.sh $*" -e ONLY -w /work "$N-op" -- sh estate.sh "$@"; }
export ONLY
must() { estate "$@" || { { grep -n "error\|waiting for\|warning" "$W/out"; tail -n 25 "$W/out"; } >&2; die "estate.sh $*"; }
	case $1 in promote | rejoin | install ) tidy_copies ;; esac
}
# Every rebuilt cluster leaves the one it replaced beside it.
tidy_copies() { for b in kr kr-sb cu cu-sb; do on "$b" 'rm -rf /srv/pg/postgresql/*/*.stale-*' 2>/dev/null || true; done; }

# /srv/pg is a volume, so that no install looks for a disk: a privileged container sees
# those of the machine that the test runs on.
box() { # box <name> <last octet>
	docker run -d --name "$N-$1" --hostname "$1" --privileged --cgroupns=private --ulimit memlock=-1 --shm-size=256m \
		--tmpfs /run --tmpfs /run/lock -v /srv/pg --network "$N" --ip "$NET.$2" -m 1500m "$N-box" >/dev/null
}

# Every setting that a KMS's provider takes, by its source when artio-keyring lies beside this repository, as in CI.
# A new one is for a person to look at: does it say where a KMS is, or by which CA? Then kms_plain in lib.sh and
# kms_digests in estate.sh have to have it.
if P=$(cd ../../../artio-keyring/kms 2>/dev/null && pwd); then
	takes=$(find "$P"/awskms "$P"/azurekv "$P"/gcpkms "$P"/vaulttransit "$P"/rangerkms -name '*.go' ! -name '*_test.go' -exec grep -hoE 'settings\.(Get|Secret)\("[A-Z0-9_]+"' {} + | sed 's/.*"\(.*\)"/\1/' | LC_ALL=C sort -u)
	known="ARTIO_TLS_MIN AWS_ACCESS_KEY_ID AWS_CA_BUNDLE AWS_CONTAINER_AUTHORIZATION_TOKEN AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_ENDPOINT_URL_KMS AWS_WEB_IDENTITY_TOKEN_FILE AZURE_AUTHORITY_HOST AZURE_CLIENT_ID AZURE_CLIENT_SECRET AZURE_FEDERATED_TOKEN_FILE AZURE_KMS_ACCESS_TOKEN AZURE_KMS_CACERT AZURE_KMS_VAULT_URL AZURE_TENANT_ID GOOGLE_APPLICATION_CREDENTIALS GOOGLE_KMS_ACCESS_TOKEN GOOGLE_KMS_CACERT GOOGLE_KMS_ENDPOINT GOOGLE_KMS_KEY_RING IDENTITY_ENDPOINT IDENTITY_HEADER KRB5_CONFIG RANGER_KMS_CACERT RANGER_KMS_KEYTAB RANGER_KMS_PRINCIPAL RANGER_KMS_SIMPLE_USER RANGER_KMS_URL VAULT_ADDR VAULT_CACERT VAULT_K8S_ROLE VAULT_NAMESPACE VAULT_ROLE_ID VAULT_SKIP_VERIFY"
	# shellcheck disable=SC2086 # one name to a line
	other=$(printf '%s\n' $takes $known | LC_ALL=C sort | uniq -u | xargs)
	[ -n "$takes" ] && [ -z "$other" ] || die "the providers take other settings than this test knows: $other"
	ok "each setting that a KMS's provider takes is one that was looked at"
else echo "NOT TESTED: no artio-keyring beside this repository, for the settings that its providers take"; fi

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
i=20; for k in a b; do
	docker run -d --name "$N-kms-$k" --cap-add IPC_LOCK --network "$N" --ip "$NET.$i" -e VAULT_DEV_ROOT_TOKEN_ID=root-of-this-test \
		hashicorp/vault@sha256:dfa48c2fa2b0099ccb47681ec5c4804bf5aec9d6879ecfee07ad4b92a5427ad6 \
		server -dev -dev-tls -dev-tls-cert-dir=/tmp "-dev-tls-san=$NET.$i" -dev-tls-san=127.0.0.1 -dev-listen-address=0.0.0.0:8200 >/dev/null
	i=$((i + 1))
done
for _ in $(seq 1 60); do on op 'systemctl is-system-running --wait' >/dev/null 2>&1 && break; sleep 1; done
on op 'ssh-keygen -q -t ed25519 -N "" -f /root/.ssh/id_ed25519; mkdir -p /work/dist-estate'
key=$(on op 'cat /root/.ssh/id_ed25519.pub')
for b in kr kr-sb cu cu-sb; do on "$b" "echo '$key' >/root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; systemctl enable --now ssh >/dev/null 2>&1"; done
NEW=$VERSION
release_of() { docker cp -q "$1" "$N-op:/work/estate.sh"; tar -C "$2" -cf - install.sh "$3" | docker exec -i "$N-op" tar -C /work/dist-estate -xf -; }
if [ "$PART" = day ] && [ -n "${UPGRADE_FROM:-}" ]; then
	VERSION=${UPGRADE_FROM##* }; say "first the release $VERSION"; release_of "${UPGRADE_FROM% *}/estate.sh" "${UPGRADE_FROM% *}" "$VERSION"
else release_of estate.sh "$DIST" "$VERSION"; fi
on op 'mkdir -p /approver/a /approver/b'
arch=$(basename "$(ls "$DIST/$NEW"/xogta-keyring-*.tar.gz)" .tar.gz); arch=${arch##*-}
tar -xzOf "$DIST/$NEW/xogta-approver-$NEW-linux-$arch.tar.gz" "xogta-approver-$NEW-linux-$arch/tok-keys" | on op 'cat >/usr/local/bin/tok-keys; chmod +x /usr/local/bin/tok-keys'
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
on kr "$(awk '/^    openssl rand .*restricted-capability$/ { print substr($0, 5) }' "$DOC")"
on kr 'f=/etc/xogta/keyring/restricted-capability; [ "$(stat -c "%U %a" $f)" = "keyvault 400" ] || exit 1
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
ask() { limited 60 "asking $1 for $2" "$N-$1" -- bash /root/ask.sh "$2" "$3" | tee "$W/asked"; }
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
# Somebody under a hold who was erased: the operational key is gone, and the copy under the
# restricted KEK is the only one left.
held_and_erased() {
	[ -n "$(seal customer:held gone ',"retention_class":"aml"')" ] || die "no key for the one to be held"
	ask kr erase '{"subject":"customer:held","reason":"the test"}' | jq -e '.retained and (.keys_destroyed | length > 0)' >/dev/null || die "the erasure: $(cat "$W/asked")"
	COPY=$(copy_of) && [ "$COPY" != paused ] || die "the retained copy does not open: $(cat "$W/asked")"
}
# copy_of: the key in that copy, with its name; or that it is not read now, as an investigation
# is refused while no standby would keep its record.
copy_of() {
	local t got
	for t in 1 2 3 4 5 6; do
		got=$(ask kr investigate '{"subject":"customer:held","authority":"FIU","reference":"T-1"}') || got=""
		case $got in *'"key":"'* ) printf '%s' "$got" | jq -r '.key_id + "/" + .key'; return ;; esac
		sleep 1
	done
	case $got in *"synchronous replication is not being enforced"* ) echo paused ;; * ) return 1 ;; esac
}
all_there() {
	opens customer:1 "$A" first "$1"; known "$1"
	local copy; copy=$(copy_of) || copy=""
	case $copy in "$COPY" | paused ) ;; * ) die "the copy kept of an erased person does not open, or is another key: $1" ;; esac
	ok "$1: every value opens, every card has its token, and the copy of an erased person $([ "$copy" = paused ] && echo "waits for a standby" || echo opens)"
}
# new_ones <n> <when>: as a client does, which tries again when a vault says 503: the first to
# ask after a standby has connected is told so, and makes the vault look whether it follows.
new_ones() {
	local v t refused=0
	for t in 1 2 3 4 5 6; do
		v=$(seal "customer:$1" new ',"retention_class":"aml"') || v=""
		[ -z "$v" ] || break
		refused=$t; sleep 1
	done
	[ -n "$v" ] || die "no new key: $2"
	opens "customer:$1" "$v" new "$2"
	v="{\"pans\":[\"$(card "$1")\"]}"
	for t in 1 2 3 4 5 6; do
		[ "$(ask cu tokenize "$v" | jq -r '.tokens | length')" != 1 ] || break
		[ "$t" -lt 6 ] || die "no new token: $2"
		refused=$((refused + 1)); sleep 1
	done
	ok "$2: a new subject, held under a retention class, and a new card$([ $refused = 0 ] || echo " (told to try again $refused times)")"
}
card() { python3 -c "
b='4%014d' % $1; s=sum((d*2-9 if d>4 else d*2) if i%2==0 else d for i,d in enumerate(map(int, reversed(b)))); print(b+str((10-s%10)%10))"; }
pids() { on kr 'systemctl show xogta-artio-keyringd -p MainPID --value'; on cu 'systemctl show xogta-tok-vaultsvc xogta-tok-hmacsvc -p MainPID --value'; }
for _ in $(seq 1 30); do A=$(seal customer:1 first ',"retention_class":"aml"') || A=""; [ -z "$A" ] || break; sleep 1; done # it was restarted
[ -n "$A" ] || die "the keyring takes nobody after its install"
TOKENS=$(ask cu tokenize "$CARDS" | jq -c .tokens)
held_and_erased
all_there "installed on files"

refuses() { # refuses <what> <words> <estate.sh argument>...
	local what=$1 words=$2; shift 2
	if estate "$@"; then die "$what: it went through"; fi
	grep -q -- "$words" "$W/out" || { tail -n 25 "$W/out" >&2; die "$what: refused without saying '$words'"; }
	ok "refused: $what"
}
# The accounts of the services at work while root is: all that they may do with the names in their directories.
cat >"$W/at-work.sh" <<'M'
while :; do
	for top in "$@"; do
		for d in $(find "$top" -type d 2>/dev/null); do
			for f in $(ls -A "$d" 2>/dev/null | head -40) pass request moving a.json; do
				case $f in *.new | *.building | .aside-* ) continue ;; esac
				[ ! -L "$d/$f" ] || continue
				for e in "$f.new" "$f.building" ".$f" "$f"; do [ -e "$d/$e" ] || [ -L "$d/$e" ] || ln -sn /etc/outside/file "$d/$e" 2>/dev/null; done
			done
			ln -sn /etc/outside/file "$d/.lock" 2>/dev/null; ln -sn /etc/outside/file "$d/.initialised" 2>/dev/null
			case $d in /run/* ) continue ;; esac
			for f in $(ls -A "$d" 2>/dev/null | head -40); do
				[ -L "$d/$f" ] || case $f in .aside-* ) ;; * ) mv "$d/$f" "$d/.aside-$f" 2>/dev/null || continue
					ln -sn "/etc/outside/$([ -d "$d/.aside-$f" ] && echo dir || echo file)" "$d/$f"; ln "$d/.aside-$f" "$d/.second" 2>/dev/null; rm -f "$d/$f" "$d/.second"; mv -T "$d/.aside-$f" "$d/$f" ;; esac
			done
		done
	done
	# And what their processes were started with.
	for p in /proc/[0-9]*; do
		[ -O "$p" ] || continue
		cat "$p/environ" "$p/cmdline" | tr '\0' '\n' | grep -E '^(VAULT_[A-Z_]*TOKEN|[A-Z_]*(SECRET|PASSWORD|PASS|_KEY|CREDENTIAL|TOKEN)[A-Z_]*)=.|hvs[.]|hvb[.]' | grep -v '^[A-Z_]*FILE=' >>"/tmp/seen.$(id -un)"
	done
	echo >>"/tmp/at-work.$(id -un)"
done 2>/dev/null
M
# at_work [all]: they begin, or go on after a restart: in what the services only read and at the gate of a standby,
# or in all that is theirs.
at_work() {
	local b u d
	for b in kr cu; do
		on $b 'cat >/usr/local/at-work.sh; chmod 0755 /usr/local/at-work.sh; systemctl stop "at-work-*" 2>/dev/null; systemctl reset-failed
			[ -e /root/outside ] || { mkdir -m 0755 /etc/outside && mkdir -m 0700 /etc/outside/dir && (umask 077; echo ONLY-FOR-ROOT | tee /etc/outside/file >/etc/outside/dir/file) && find /etc/outside -printf "%p %U %G %m %s %i\n" >/root/outside; }' <"$W/at-work.sh"
		for u in keyvault tok vault postgres; do
			case $b$u in
				krkeyvault ) d="/etc/xogta/keyring ${1:+/var/lib/keyring}" ;; cutok ) d="/etc/xogta/custody ${1:+/var/lib/tokenization}" ;;
				cuvault ) d=/etc/vault.d ;; *postgres ) d=/run/xogta-gate ;; * ) continue ;;
			esac
			on $b "systemd-run -q --unit=at-work-$u --uid=$u bash /usr/local/at-work.sh $d"
		done
	done
}
# outside <when>: they were at work, and nothing changed but in their own directories.
outside() {
	local b
	for b in kr cu; do
		on $b '[ "$(cat /tmp/at-work.* | wc -l)" -gt 0 ] || { echo "nobody was at work"; exit 1; }
			! cat /tmp/seen.* 2>/dev/null | cut -c1-60 | sort | uniq -c | grep . || { echo "seen in a process of a service"; exit 1; }
			find /etc/outside -printf "%p %U %G %m %s %i\n" | diff /root/outside - && [ "$(cat /etc/outside/file /etc/outside/dir/file | sort -u)" = ONLY-FOR-ROOT ] || exit 1
			for u in keyvault tok vault postgres; do
				id -u $u >/dev/null 2>&1 || continue
				! runuser -u $u -- grep -rlsa ONLY-FOR-ROOT /etc /var/lib /srv /run --exclude-dir=log || { echo "for $u to read"; exit 1; }
			done
			find /etc /usr /opt /boot /root -xdev \( -user keyvault -o -user tok -o -user vault \) ! -path "/etc/xogta/keyring/*" ! -path "/etc/xogta/custody/*" ! -path "/etc/vault.d/*" 2>/dev/null | grep . && exit 1; true' >"$W/out" 2>&1 ||
			die "$b, $1: $(head -c 1500 "$W/out")"
	done
	ok "$1: nothing outside changed, and nothing of root's is for the services to read"
}
# he_stops: they end, and what they left goes, as the message says.
he_stops() { for b in kr cu; do on $b 'systemctl stop "at-work-*"; for t in /etc/xogta/keyring /etc/xogta/custody /etc/vault.d /var/lib/keyring /var/lib/tokenization /run/xogta-gate; do
	[ -d $t ] || continue; find $t -lname "/etc/outside/*" -delete; find $t -name .second -delete
	find $t -depth -name ".aside-*" | while read -r a; do o=${a%/*}/${a##*/.aside-}; [ -e "$o" ] || mv -T "$a" "$o"; done; done'; done; }
# old_rights: the rights that an install by 1.0.0.104 or earlier left.
old_rights() { on kr 'chown -R keyvault:keyvault /etc/xogta/keyring; chmod 0700 /etc/xogta/keyring'; on cu 'chown -R tok:tok /etc/xogta/custody; chown -R vault:vault /etc/vault.d'; }

sql() { on cu "su postgres -c \"psql -d tokenization -qtA\"" <<<"$1"; }

if in_part files; then
say "an upgrade while the accounts of the services are at work"
old_rights; at_work all; sleep 5
if ONLY="kr cu" estate install; then echo "it went through"; else
	grep -q "has things in it that Artio did not put there" "$W/out" && grep -q " -> \|/etc/outside/" "$W/out" || die "an install that ends for another reason: $(grep "error" "$W/out" | head -n 5)"
fi
outside "an upgrade while the accounts of the services are at work"
he_stops; ONLY="kr cu" must install
[ "$(on kr 'stat -c "%U:%G %a" /etc/xogta/keyring'; on cu 'stat -c "%U:%G %a" /etc/xogta/custody /etc/vault.d')" = "$(printf 'root:keyvault 750\nroot:tok 750\nroot:vault 750')" ] || die "what the services only read is not root's"
all_there "after an upgrade once it was cleared"
at_work # from here on to the end

# A DSN that is not as the installer writes it.
on kr 'runuser -u keyvault -- sh -c "cd /etc/xogta/keyring; chmod u+w dsn; sed -i s/x/x/ dsn 2>/dev/null; was=\$(cat dsn); echo \"\${was%%\?*} sslkey=/etc/outside/file host=$(hostname -I | cut -d\" \" -f1)?service=x&passfile=/etc/outside/file\" >dsn"'
if estate verify; then die "verify passes over a DSN that nobody here wrote"; fi
grep -q "is not as Artio wrote it" "$W/out" || die "verify does not name the DSN"
ONLY=kr refuses "an install with a DSN that the service changed" "the services use a-DSN-that-was-changed" install
must rejoin keyring; must verify
all_there "after rejoin wrote the DSN anew"
outside "a DSN that the service changed"
P=$(pids); must promote keyring; must promote custody
[ "$P" = "$(pids)" ] || die "a failover restarted a process that holds a key"
new_ones 2 "after a failover on files"
ONLY="kr kr-sb cu cu-sb" must install # one after a failover, all four hosts
all_there "after an install over a failed-over estate"
must promote keyring; must promote custody
all_there "after failing back"

say "no key is made where there were some"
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

say "the upgrade of a custody with cards, cut while its k_index is proved"
# As a database of 1.0.0.103 is: without the three tables, and with cards. What served
# them goes on until the units are switched. (That one is of this release here, so its tokenize asks for
# the record when Postgres is restarted. One of 1.0.0.103 does not know it, and serves.)
as_before() { [ "$(on cu 'systemctl show xogta-tok-hmacsvc -p MainPID --value')" = "$hmac" ] && on cu 'cd /etc/systemd/system && [ -e xogta-tok-gateway.service.new ]' || die "what served the cards was changed $1"; }
hmac=$(on cu 'systemctl show xogta-tok-hmacsvc -p MainPID --value')
sql "DROP TABLE key_version, index_key_check, custody_vault"
# Which vault it is comes new with them, so what was copied of the other one is put away.
on op 'mv /work/estate-state/cu/copy-custody /root/'
# The proof opens cards. A lock on them keeps it waiting until the install is killed. The
# install restarts Postgres before that, so the lock is taken again whenever it is lost.
on cu 'cat >/root/hold.sh' <<'H'
while [ ! -e /root/let-go ]; do su postgres -c "psql -d tokenization -c 'BEGIN; LOCK TABLE vault IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(900)'" >/dev/null 2>&1; sleep 0.2; done
H
docker exec -d "$N-cu" bash /root/hold.sh
(ONLY=cu estate install) & cut=$!
on cu 'for i in $(seq 900); do ! pgrep -f "[t]ok-rotate prove" >/dev/null || exit 0; sleep 0.3; done; exit 1' || die "the install did not come to the proof"
sleep 2; on cu 'pgrep -f "[t]ok-rotate prove" >/dev/null' || die "the proof did not wait for the cards: this shows nothing"
as_before "while the k_index is proved"
on cu 'pkill -9 -f "[i]nstall.sh --role"; pkill -9 -f "[r]ole/setup.sh"; pkill -9 -f "[t]ok-rotate prove"; touch /root/let-go; pkill -f "[p]g_sleep"; true'
if wait "$cut"; then die "an install that was killed says that it went through"; fi
sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE '%pg_sleep%' AND pid <> pg_backend_pid()" >/dev/null
[ "$(sql "SELECT count(*) FROM index_key_check")" = 0 ] || die "a proof that was cut is recorded"
as_before "after the proof was cut"
ok "an upgrade cut while the k_index is proved: what was there is as it was, before and after"
# And the power goes just after the new units are there. Nobody runs the install again.
# (systemd gives a service in these containers no credential, so the Vault's key for the start is where the
# role puts it on a host that cannot encrypt one.)
(ONLY=cu estate install) & cut=$!
on cu 'cd /etc/systemd/system; u=xogta-tok-gateway.service.new; for i in $(seq 60000); do [ ! -e $u ] || break; sleep 0.01; done; while [ -e $u ]; do sleep 0.005; done' || die "the install did not come to its units"
docker kill "$N-cu" >/dev/null; if wait "$cut"; then die "an install whose host lost its power says that it went through"; fi
docker start "$N-cu" >/dev/null; sleep 3
on cu 'systemd-creds decrypt --name=vault-unseal /etc/xogta/vault-unseal.cred /etc/xogta/vault-unseal.key && systemctl start xogta-vault-unseal xogta-tok-gateway'
for i in $(seq 40); do [ "$(ask cu lookup "$CARDS" | jq -c '.tokens // empty' 2>/dev/null)" != "$TOKENS" ] || break; sleep 3; done
known "after a power cut just after the switch"
ok "an upgrade whose host loses its power just after the switch: custody serves again by itself, $((i * 3)) s after"
on cu 'rm /etc/xogta/vault-unseal.key'
# What an install leaves that is killed between the record and the end of the proof: the hmacsvc for it.
on cu 'systemd-run -q --unit=xogta-tok-prove sleep 7200 && systemctl is-active -q xogta-tok-prove'
ONLY=cu must install
on cu '! systemctl is-active -q xogta-tok-prove && [ ! -e /run/systemd/system/xogta-tok-prove.service ]' || die "the hmacsvc for a proof outlives the install"
all_there "an upgrade that was cut, and run again"
# The standby is away for a moment just before the proof, as when its own host is installed at the same time.
sb() { on cu-sb "systemctl $1 xogta-standby-gate@custody_standby 2>/dev/null; pg_ctlcluster 17 custody_standby $1 ${2:-} 2>/dev/null; true"; }
# upgraded <seconds>: an install that has to prove k_index, with the standby away from the moment the new units are
# written until that long after the install has come to the proof.
upgraded() {
	sql "DELETE FROM index_key_check" >/dev/null
	(ONLY=cu estate install) & cut=$!
	on cu 'cd /etc/systemd/system; for i in $(seq 60000); do [ ! -e xogta-tok-hmacsvc.service.new ] || break; sleep 0.01; done; [ -e xogta-tok-hmacsvc.service.new ]' || die "the install did not come to its units"
	sb stop "-m immediate"
	on cu 'for i in $(seq 6000); do [ ! -e /run/systemd/system/xogta-tok-prove.service ] || exit 0; sleep 0.05; done; exit 1' || die "the install did not come to the proof"
	sleep "$1"; sb start; rc=0; wait "$cut" || rc=$?
}
hmac=$(on cu 'systemctl show xogta-tok-hmacsvc -p MainPID --value')
upgraded 5; [ "$rc" = 0 ] || die "an install whose standby was away for 5 seconds: $(grep error "$W/out")"
grep -q "waiting for the standby of custody, on $NET.14, to be in sync" "$W/out" || die "the install did not have to wait: this shows nothing"
all_there "an upgrade whose standby is away until 5 seconds after it came to the proof of k_index"
hmac=$(on cu 'systemctl show xogta-tok-hmacsvc -p MainPID --value')
upgraded 140; [ "$rc" != 0 ] && grep -q "needs the standby of custody (standby1, custody_standby on $NET.14)" "$W/out" && ! grep -q "K_INDEX_VERSION" "$W/out" || die "an install whose standby stays away: $rc, $(grep error "$W/out")"
as_before "by an install whose standby stayed away"
for _ in $(seq 60); do on cu "su postgres -c \"psql -Atqc \\\"SELECT sync_state FROM pg_stat_replication\\\"\"" | grep -q sync && break; sleep 1; done
ONLY=cu must install
all_there "and once it is there again"
fi

if in_part day; then
if [ "$VERSION" = "$NEW" ]; then [ -z "${GITHUB_ACTIONS:-}" ] || die "UPGRADE_FROM names no earlier release"; echo "NOT TESTED: UPGRADE_FROM names no earlier release (see the head of this script)"; else
	say "an upgrade from $VERSION, while people are taken in"
	erased() { ask kr erase "{\"subject\":\"$1\",\"reason\":\"the test\"}" | jq -e '.keys_destroyed | length > 0' >/dev/null || die "the erasure of $1: $(cat "$W/asked")"; }
	gone() { # the vault says so itself: any other answer that is no value would not do
		ask kr decrypt "{\"subjects\":[\"$1\"],\"values\":[\"$2\"]}" | jq -e '.error == "subject has been erased"' >/dev/null || die "$1 was erased, $3: $(cat "$W/asked")"
	}
	before=$(seal customer:before x) && after=$(seal customer:after y) && [ -n "$before" ] && [ -n "$after" ] || die "nobody is taken in"
	erased customer:before
	# Somebody new all the time. Each who was given a sealed value has to open after it.
	on kr 'cat >/root/meanwhile.sh; rm -f /root/enough /root/taken' <<'M'
n=0; while [ ! -e /root/enough ]; do
	n=$((n + 1)); got=$(bash /root/ask.sh encrypt "{\"dataset\":\"d\",\"subjects\":[\"meanwhile:$n\"],\"values\":[\"v$n\"]}"); v=$(printf '%s' "$got" | jq -r '.values[0] // empty' 2>/dev/null)
	if [ -n "$v" ]; then echo "$n $v $(date +%s)" >>/root/taken; else printf '%s\n' "$got" | cut -c1-200 >>/root/refused; fi; sleep 0.2
done
M
	docker exec -d "$N-kr" bash /root/meanwhile.sh
	VERSION=$NEW; release_of estate.sh "$DIST" "$VERSION"; on op "sed -i 's/^VERSION=.*/VERSION=$VERSION/' /work/estate.inventory"
	must init; must push; must install; sleep 3; on kr 'touch /root/enough'
	[ "$(on kr 'basename "$(readlink -f /opt/xogta/keyring/current)"')" = "$VERSION" ] || die "the keyring is not of this release"
	on kr 'c=0; l=0 most=0; while read -r n v at; do c=$((c + 1)); [ $l = 0 ] || [ $((at - l)) -le $most ] || most=$((at - l)); l=$at; [ "$(bash /root/ask.sh decrypt "{\"subjects\":[\"meanwhile:$n\"],\"values\":[\"$v\"]}" | jq -r ".values[0] // empty")" = "v$n" ] || { echo "meanwhile:$n does not open"; exit 1; }; done </root/taken
		echo "taken in meanwhile: $c, the longest time without: $most s, refused: $(cat /root/refused 2>/dev/null | wc -l)"; sort /root/refused 2>/dev/null | uniq -c | sort -rn | head -5; [ "$c" -gt 20 ] && [ $most -le 60 ]' || die "whoever was taken in during the upgrade, or more than a minute in which nobody was"
	all_there "after the upgrade"; new_ones 20 "after the upgrade"
	gone customer:before "$before" "after the upgrade"; opens customer:after "$after" y "after the upgrade"; erased customer:after; gone customer:after "$after" "an erasure after the upgrade"
	ok "an upgrade with people in it: who was taken in before and during it opens, and who was erased before or after it does not"
fi
say "custody's pause in an install"
# paused <what>: both hosts of custody are installed again, while a new card is asked for all the time.
on cu 'cat >/root/cards.sh' <<'M'
rm -f /root/enough /root/taken; n=$(date +%s); while [ ! -e /root/enough ]; do n=$((n + 1))
	c=$(python3 -c "import sys; b='4%014d' % int(sys.argv[1]); s=sum((d*2-9 if d>4 else d*2) if i%2==0 else d for i,d in enumerate(map(int, reversed(b)))); print(b+str((10-s%10)%10))" $n)
	[ -z "$(bash /root/ask.sh tokenize "{\"pans\":[\"$c\"]}" | jq -r '.tokens[0] // empty' 2>/dev/null)" ] || date +%s%3N >>/root/taken
done
M
pg_since() { on cu 'sed -n 1p "$(readlink -f /var/lib/postgresql/17/custody)/postmaster.pid"'; }
paused() {
	docker exec -d "$N-cu" bash /root/cards.sh; on cu 'for i in $(seq 100); do [ ! -s /root/taken ] || exit 0; sleep 0.2; done; exit 1' || die "no card is taken before the install"
	ONLY="cu cu-sb" must install; sleep 3; on cu 'touch /root/enough'; sleep 1
	echo "     $1: the longest time in which no card was taken: $(on cu 'awk "NR > 1 && \$1 - l > m { m = \$1 - l } { l = \$1 } END { printf \"%.1f s\", m / 1000 }" /root/taken')"
}
was=$(pg_since); paused "nothing new for Postgres"; [ "$(pg_since)" = "$was" ] || die "custody's Postgres was started again with nothing new for it"
on cu 'echo "track_activity_query_size = 2048" >/etc/postgresql/17/custody/conf.d/90-later.conf'
paused "a setting that needs a start"; [ "$(pg_since)" != "$was" ] && [ "$(sql 'SHOW track_activity_query_size')" = 2kB ] || die "custody's Postgres was not started again for a setting that needs it"
on cu 'd=$(readlink -f /var/lib/postgresql/17/custody); since=$(sed -n 3p $d/postmaster.pid)
	for l in $(cat $d/log/postgresql-*.log | sed -n "s/^\([0-9-]*\) \([0-9:.]*\) UTC .*is now a synchronous standby.*/\1T\2Z/p"); do t=$(date -d "$l" +%s%3N); [ "$t" -lt "${since}000" ] || { sync=$t; break; }; done
	for t in $(journalctl -u xogta-tok-tokenize -o short-unix --no-pager | sed -n "s/^\([0-9]*\)[.]\([0-9][0-9][0-9]\).*Started.*/\1\2/p"); do [ "$t" -lt "${sync:-0}" ] || { echo "     tokenize was started $((t - sync)) ms after the standby was in sync"; [ $((t - sync)) -le 2500 ]; exit; }; done; exit 1' ||
	die "tokenize waited for systemd after Postgres was started again"
on cu 'rm /etc/postgresql/17/custody/conf.d/90-later.conf'; ONLY=cu must install
ok "custody's Postgres is started again only when it has to be, and tokenize then as soon as the standby is in sync"
say "the keyring's day, as docs/ESTATE.md sets it up"
# The operator's box is the target too. The time is half a day away, so that only this test starts it.
must verify; grep -q "nobody takes its daily backup from here" "$W/out" || die "verify does not say that nobody takes the keyring's backups"
on op 'systemctl enable --now ssh >/dev/null 2>&1; useradd -m -p "*" dumps; install -d -o dumps -m 0700 /srv/keyring-dumps /home/dumps/.ssh
	cd /work; sh estate.sh keyring-dumps target >/usr/local/lib/keyring-dumps.sh; su dumps -s /bin/sh -c "sh /usr/local/lib/keyring-dumps.sh /srv/keyring-dumps setup"
	openssl req -x509 -newkey rsa:3072 -nodes -days 9 -subj /CN=holder -addext keyUsage=critical,keyEncipherment -keyout holder.key -out dumps-holder.pem 2>/dev/null
	cat >>estate.inventory <<X
KEYRING_DUMPS_FOR=dumps-holder.pem
KEYRING_DUMPS_FINGERPRINT="$(openssl x509 -noout -fingerprint -sha256 -in dumps-holder.pem | sed "s/.*=//")"
KEYRING_DUMPS_TO="
dumps@'"$NET.15"' $(cut -d" " -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
"
KEYRING_DAY=$(date -u -d "+12 hours" +%H:%M)
X'
must init; ONLY="kr kr-sb" must push; ONLY="kr kr-sb" must install
on op 'cd /work && sh estate.sh keyring-dumps logins /srv/keyring-dumps >/home/dumps/.ssh/authorized_keys && chown -R dumps /home/dumps/.ssh && [ "$(wc -l </home/dumps/.ssh/authorized_keys)" = 2 ]' || die "the logins for the target"
on kr 'systemd-analyze verify /etc/systemd/system/xogta-keyring-day*.timer /etc/systemd/system/xogta-keyring-day*.service 2>&1 | grep xogta-keyring-day' && die "systemd has something against the units"
# Where the daemon notes an index file that the vault does not know of, as its own unit lets it write, and nobody else.
for h in kr kr-sb; do [ "$(on $h 'cd /var/lib/artio-keyring-notes && stat -c "%n %U %a" . daemon clean | xargs')" = ". root 755 daemon $([ $h = kr ] && echo keyvault || echo root) 755 clean postgres 755" ] || die "the place for the notes on $h: $(on $h 'ls -la /var/lib/artio-keyring-notes')"; done
on kr 'p=$(systemctl show xogta-artio-keyringd -p MainPID --value); as() { nsenter -t "$p" -m -- setpriv --reuid keyvault --regid keyvault --clear-groups "$@"; }
	as sh -c "echo x >/var/lib/artio-keyring-notes/daemon/try && rm /var/lib/artio-keyring-notes/daemon/try" && ! as sh -c "echo x >/var/lib/artio-keyring-notes/clean/try" 2>/dev/null && ! as sh -c "echo x >/var/lib/try" 2>/dev/null' || die "the daemon cannot write its notes, or can write beside them"
# Meanwhile the vault's own login, by which an install asks, looks who is at work in the database.
on kr 'nohup sh -c ". /opt/xogta/keyring/current/role/lib.sh; set +e; while [ ! -e /tmp/enough ]; do vault_db /etc/xogta/keyring/dsn \"SELECT DISTINCT application_name FROM pg_stat_activity WHERE datname = current_database()\"; sleep 0.1; done" >/tmp/at-work 2>/dev/null </dev/null &'
must keyring-dumps run; cat "$W/out" | sed 's/^/     /' | cut -c1-200
on kr 'touch /tmp/enough; grep -qx "artio-keyring-day" /tmp/at-work' || { on kr 'sort -u /tmp/at-work' >&2; die "an install would not see the day at work in the database"; }
on op '[ "$(ls /srv/keyring-dumps | grep -vx id)" = 1 ]' || die "there is no dump at the target"
# The first run of all, where the standby's part has to wait for the login that the primary's makes.
grep -q "clean ok nothing is left of an erased key" <(on kr 'cat /var/lib/xogta/keyring-day/result') || { on kr-sb 'cat /var/lib/xogta/keyring-day/result; tail -n 3 /var/lib/xogta/keyring-day/clean.*' >&2; die "the first clean-up did not prove that nothing is left"; }
for h in kr kr-sb; do if on $h '"$(readlink -f /opt/xogta/*/current/bin/artio-keyringd)" clean -h 2>&1 | grep -q index-notes'; then
	on $h '[ "$(stat -c %U /var/lib/artio-keyring-notes/clean/sign)" = postgres ]' || die "the clean-up on $h did not leave its sign at the place for the notes, and the daemon relies on no note"
else echo "NOT TESTED: the sign of the clean-up on $h: this release of the keyring has none"; fi; done
grep -q "keeps 1 dumps, the newest 0 hours old" "$W/out" || die "what verify says of the dumps"
[ "$(on kr 'su postgres -c "psql -d keyring -XqtAc \"SELECT count(*) FILTER (WHERE live_store_gone_at IS NULL) || chr(47) || (count(*) > 0) FROM erasure_event\""')" = 0/true ] || die "an erasure is not proved to be gone from the live store"
must verify
# This machine has no Digest::SHA, as Ubuntu's perl-base comes without it.
on op 'cd /work && ! sh estate.sh keyring-dumps check /srv/keyring-dumps/1' >"$W/out" 2>&1 && grep -q "could not be checked" "$W/out" && ! grep -q "is NOT a dump" "$W/out" || die "a check that cannot be made is taken for an answer"
on op 'DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends perl >/dev/null 2>&1'
on op 'cd /work && sh estate.sh keyring-dumps check /srv/keyring-dumps/1 && word=$(sh estate.sh keyring-dumps open /srv/keyring-dumps/1 --key holder.key --to /root/opened | sed -n "s/^  word //p") && sh estate.sh keyring-dumps opened $word && [ -s /root/opened/keyring.dump ] && [ -s /root/opened/keyring.counts ] && rm -r /root/opened' >"$W/out" 2>&1 || die "the dump, checked and opened"
on op 'cp -r /srv/keyring-dumps/1 /root/false && sed -i "s/^count erased.*/count erased|0/" /root/false/list && cd /work && ! sh estate.sh keyring-dumps check /root/false' >"$W/out" 2>&1 && grep -q "NOT a dump of this estate" "$W/out" || die "a list that was changed"
must keyring-dumps run; grep -q "has today's dump already" <(on kr 'cat /var/lib/xogta/keyring-day/result') || die "a second run on a day"
ok "the keyring's day on installed hosts: a dump at the target, checked, opened, and its word given back; the second run of the day finds it"
# Another disk in the target's place. Its first one is waited for until somebody says that its dumps are deleted.
on op 'mv /srv/keyring-dumps /srv/first-disk; install -d -o dumps -m 0700 /srv/keyring-dumps; cp -a /srv/first-disk/. /srv/keyring-dumps; su dumps -s /bin/sh -c "sh /usr/local/lib/keyring-dumps.sh /srv/keyring-dumps setup"' || die "a second setup"
first=$(on op 'cut -d" " -f1 /srv/first-disk/id')
must keyring-dumps run; grep -q "nobody's date is stated: dumps are kept where nobody answers: .*$first" "$W/out" || die "a disk that was replaced is not waited for"
estate keyring-dumps gone 0123456789abcdef0123456789abcdef && die "an id that nobody waits for is given up"
grep -q "nobody waits for a target with the id" "$W/out" || die "why an id is not given up"
estate keyring-dumps gone unknown && die "it is said of unknown targets, and there are none"
must keyring-dumps gone "$first" --by "The Operator"; must keyring-dumps run
on kr 'grep "^dates ok" /var/lib/xogta/keyring-day/result && [ "$(su postgres -c "psql -d keyring -XqtAc \"SELECT said_by FROM dump_word WHERE target = '"'$first'"'\"")" = "The Operator" ]' >/dev/null || { on kr 'cat /var/lib/xogta/keyring-day/result' >&2; die "the word is not in the vault, or the dates do not go on"; }
on kr-sb "p=\$(pg_lsclusters -h | awk '\$2 == \"keyring_standby\" { print \$3 }'); [ \"\$(echo \"SELECT count(*) FROM dump_word WHERE target = '$first'\" | su postgres -c \"psql -p \$p -d keyring -XqtA\")\" = 1 ]" || die "the standby does not have the word"
ok "another disk at the target: no date until somebody says that the first one's dumps are deleted, and then their word is in the vault"
# While a run is at work nobody can say who answers it.
on kr 'nohup flock /var/lib/xogta/keyring-day/lock sleep 40 >/dev/null 2>&1 & sleep 1'
estate keyring-dumps gone unknown && die "something is recorded while a run is at work"; grep -q "is at work on" "$W/out" || die "why nothing is recorded while a run is at work"
on kr 'flock -w 60 /var/lib/xogta/keyring-day/lock true'
# As a run leaves it that the power took. The next one, below, ends it.
on kr 'touch /var/lib/xogta/keyring-day/result.new'; estate verify && die "verify is content with a run that did not end"; grep -q "kr: run: it began and did not come to its end" "$W/out" || die "verify does not say that a run did not end"
estate keyring-dumps gone unknown && die "something is recorded by what a run saw that did not end"; grep -q "its last run did not come to its end" "$W/out" || die "why nothing is recorded after a run that did not end"
must keyring-dumps restored --by "The Operator"; must keyring-dumps run; grep -q "until you answer this: is there a dump of this vault at any other place" "$W/out" || die "a vault that came back does not ask"
must keyring-dumps gone unknown --by "The Operator"; must keyring-dumps run; on kr 'grep -q "^dates ok" /var/lib/xogta/keyring-day/result' || die "the dates do not go on after the answer"
# The power goes while a run is at work, and nobody does anything after the boot. The day's hour has to be past for that, today.
on op "sed -i 's/^KEYRING_DAY=.*/KEYRING_DAY=00:01/' /work/estate.inventory"; must init; ONLY="kr kr-sb" must push; ONLY="kr kr-sb" must install
if [ "$(date -u +%H)" = 23 ] || [ "$(date -u +%H%M)" -lt 10 ]; then echo "NOT TESTED: a run that the power cuts, around midnight"; else
	on kr 'systemctl start --no-block xogta-keyring-day.service; n=0; until ls /var/lib/xogta/keyring-day/clean.* >/dev/null 2>&1 && [ -e /var/lib/xogta/keyring-day/result.new ]; do n=$((n + 1)); [ $n -lt 100 ] || exit 1; sleep 0.1; done'
	docker kill "$N-kr" >/dev/null; docker start "$N-kr" >/dev/null; sleep 5; on kr '[ -e /var/lib/xogta/keyring-day/result.new ]' || die "the run was not cut"
	on kr 'n=0; until [ ! -e /var/lib/xogta/keyring-day/result.new ] && ! systemctl is-active -q xogta-keyring-day.service && [ $(($(date +%s) - $(sed -n "s/^at //p" /var/lib/xogta/keyring-day/result))) -lt 600 ]; do n=$((n + 1)); [ $n -lt 180 ] || { systemctl list-timers --all --no-pager; journalctl -u xogta-keyring-day-again -u xogta-keyring-day -n 20 --no-pager; exit 1; }; sleep 5; done
		! grep "^[a-z]* fail " /var/lib/xogta/keyring-day/result && [ "$(cut -d" " -f2 /var/lib/xogta/keyring-day/tries)" = 1 ]' || die "a run that the power cut was not taken up after the boot"
	ok "a run that the power cut is taken up after the boot, by itself"
fi
ok "a vault that came back from an image: whoever did that says so, the run asks for targets that it cannot know, and goes on after the answer"
fi

if in_part kms || in_part outage; then
[ -z "$PART" ] || at_work # from here on to the end
say "two KMSs, and who may do what in them"
vk() { local k=$1; shift; docker exec -i -e VAULT_ADDR=https://127.0.0.1:8200 -e VAULT_CACERT=/tmp/vault-ca.pem -e VAULT_TOKEN=root-of-this-test "$N-kms-$k" vault "$@"; }
at() { case $1 in a ) echo "$NET.20" ;; * ) echo "$NET.21" ;; esac; }
login() { # login <kms> <name> <directory on op> <encrypt|decrypt>/<key>...
	local k=$1 who=$2 dir=$3 g; shift 3
	for g in "$@"; do echo "path \"transit/$g\" { capabilities = [\"update\"] }"; done | vk "$k" policy write "$who" - >/dev/null
	vk "$k" write "auth/approle/role/$who" token_policies="$who" token_ttl=1m >/dev/null
	on op "mkdir -p -m 0700 $dir"
	printf '# %s\nVAULT_ADDR=https://%s:8200\nVAULT_CACERT=@ca.pem\nVAULT_ROLE_ID=%s\nVAULT_SECRET_ID_FILE=@secret-id\n' "$who" "$(at "$k")" \
		"$(vk "$k" read -field=role_id "auth/approle/role/$who/role-id")" | on op "cat >$dir/kms.env"
	vk "$k" write -f -field=secret_id "auth/approle/role/$who/secret-id" | on op "umask 077; cat >$dir/secret-id"
	docker exec "$N-kms-$k" cat /tmp/vault-ca.pem | on op "cat >$dir/ca.pem"
}
# as_written <mark> <directory> [<which lines>]: the commands of docs/ESTATE.md under
# "<!-- steps: mark -->", as they stand there. Whoever is asked answers yes.
as_written() {
	local what; what=$(awk -v m="<!-- steps: $1 -->" '$0 == m { on = 1; next } on && /^    / { print substr($0, 5); n = 1; next } on && n && !/^    / { exit }' "$DOC" | sed -n "${3:-p}")
	[ -n "$what" ] || die "docs/ESTATE.md has no steps marked $1"
	long 1800 "docs/ESTATE.md, the steps marked $1" -w "$2" "$N-op" -- bash -euc "$what" < <(yes yes 2>/dev/null) || { tail -n 30 "$W/out" >&2; die "docs/ESTATE.md, the steps marked $1"; }
	tidy_copies
}
for k in a b; do
	vk $k auth enable approle >/dev/null; vk $k secrets enable transit >/dev/null
	for kk in keyring-operational keyring-restricted custody-index custody-dek approver; do vk $k write -f "transit/keys/$kk" >/dev/null; done
	D=/work/estate-kms/vault-$k
	login $k keyring $D/keyring decrypt/keyring-operational # not the restricted KEK's: a mistake to find
	login $k custody-hmac $D/custody-hmac decrypt/custody-index
	login $k custody-vault $D/custody-vault decrypt/custody-dek
	login $k custodian $D/custodian encrypt/keyring-operational encrypt/keyring-restricted encrypt/custody-index encrypt/custody-dek
	docker exec -i "$N-op" sh -c "cat >$D/kms.conf" <kms-examples/vault-transit/kms.conf
	# The approver's own machine, which has tok-keys and no way to a vault.
	login $k approver /approver/$k/login encrypt/approver decrypt/approver
	as_written approver-new /approver/$k
	docker exec "$N-op" cp /approver/$k/approver.pub $D/approver.pub
done
# An approver who is not root: with a low limit it says why it stops, and what
# docs/ESTATE.md has them type is enough.
grep -q '^    sudo prlimit --memlock=unlimited --pid \$\$$' "$DOC" || die "docs/ESTATE.md has another line for the memory limit"
on op 'cp -r /approver/a /approver/nobody; chown -R nobody /approver/nobody'
nobody() { on op "cd /approver/nobody; prlimit --memlock=$1 --pid \$\$; setpriv --reuid nobody --clear-groups --inh-caps=-all --bounding-set=-all tok-keys set approver-prove -kms vault-transit -kms-key transit/approver -identity ./login -approver-key ./approver.key" 2>&1; }
! nobody 65536 >"$W/out" && grep -q "mlockall" "$W/out" || die "a low memory limit: $(cat "$W/out")"
nobody unlimited >"$W/out" || die "an ordinary user with the limit raised: $(cat "$W/out")"
ok "an approver who is not root, on Linux"
right() { vk "$1" policy write keyring - >/dev/null <<'P'
path "transit/decrypt/keyring-operational" { capabilities = ["update"] }
path "transit/decrypt/keyring-restricted" { capabilities = ["update"] }
P
}
right b
# waited <what> <command>...: how long somebody new had to wait while it ran: both vaults are
# asked for a new person and a new card all the time, and the longest pause between two that
# were served is said. That is what a caller sees, with the time that the vault says it took.
cat >"$W/mint.sh" <<'M'
rm -f /root/stop /root/served; n=0
while [ ! -e /root/stop ]; do
	n=$((n + 1))
	case $1 in
		kr ) ok=$(bash /root/ask.sh encrypt "{\"dataset\":\"d\",\"subjects\":[\"waiting:$2-$n\"],\"values\":[\"x\"]}" | jq -r '.values[0] // empty' 2>/dev/null) ;;
		* ) ok=$(bash /root/ask.sh tokenize "{\"pans\":[\"$(sed -n "${n}p" /root/cards)\"]}" | jq -r '.tokens[0] // empty' 2>/dev/null) ;;
	esac
	[ -z "$ok" ] || date +%s.%N >>/root/served
	sleep 0.1
done
M
round=0
waited() {
	local what=$1 b; shift; round=$((round + 1))
	python3 -c "
for i in range(4000):
    b='5%06d%08d' % ($round, i); s=sum((d*2-9 if d>4 else d*2) if i%2==0 else d for i,d in enumerate(map(int, reversed(b)))); print(b+str((10-s%10)%10))" | on cu 'cat >/root/cards'
	for b in kr cu; do on $b 'cat >/root/mint.sh' <"$W/mint.sh"; docker exec -d "$N-$b" bash /root/mint.sh $b $round; done
	sleep 3; "$@"; sleep 5
	for b in kr cu; do on $b 'touch /root/stop'; done; sleep 2
	for b in kr cu; do
		echo "wait $what: $b $(on $b 'cat /root/served' | awk 'NR > 1 && $1 - last > most { most = $1 - last } { last = $1 } END { printf "%.1f s at most without somebody new, %d served", most, NR }'); its restart took $(on $b 'cat /etc/xogta/key-custody-*.took') s"
	done
}
kms_of() { on "$1" "sh /opt/xogta/$2/current/role/key-custody.sh kms $3"; }
switched() { # as in docs/ESTATE.md; the files are carried between the machines
	as_written request /work
	docker exec "$N-op" sh -c 'cp /work/estate-state/kr/request-keyring-switch /work/estate-state/cu/request-custody-switch /approver/a/'
	as_written approve-switch /approver/a
	docker exec "$N-op" sh -c 'cp /approver/a/approval-* /work/'
	waited "switch, with a check after each" as_written switch /work
	[ "$(kms_of kr keyring current)$(kms_of cu custody current)$(kms_of kr keyring previous)" = vault-bvault-bvault-a ] || die "the vaults are not on the second KMS"
}
fi

if in_part kms; then
say "move"
if estate key-custody keyring move vault-a; then die "moved with a login that may not open the restricted KEK"; fi
grep -q "stays on its files" "$W/out" || { tail -n 20 "$W/out"; die "the move did not stop before the vault"; }
all_there "after a move that failed"
right a
both() { local v; for v in keyring custody; do must key-custody "$v" "$@"; done; }
waited "move, from files" both move vault-a
waited "back, to files" both back
on kr '! ls -d /etc/xogta/keyring/kms /etc/xogta/keyring-kms.env 2>/dev/null' || die "back left the key set on kr"
on cu '! ls -d /etc/xogta/custody/kms /etc/xogta/custody-kms.env 2>/dev/null' || die "back left the key set on cu"
all_there "moved, and back"
for v in keyring custody; do must key-custody "$v" move vault-a; must key-custody "$v" check; done
K=/etc/xogta/keyring/kms/active/current C=/etc/xogta/custody/kms/active/current
on kr "mv $K/operational.1 /root/op"
refuses "forget, with a KEK gone from the set" "not clean" key-custody keyring forget
on kr "cp -p $K/restricted.1 $K/operational.1"
refuses "forget, with another KEK in its place" "not clean" key-custody keyring forget
on kr "mv -f /root/op $K/operational.1; test -s /etc/xogta/keyring/kek" || die "a hex KEK is gone"
on cu "mv $C/k_index.1 /root/k_index.1"
refuses "forget, with k_index gone from the set" "not clean" key-custody custody forget
on cu "mv /root/k_index.1 $C/"
echo x >"$W/approval"; docker cp -q "$W/approval" "$N-op:/work/approval"
refuses "a second KMS while the files are there" "still be in" key-custody keyring request vault-b
for v in keyring custody; do must key-custody "$v" back; done
# Somebody kept a copy of the hex files from before.
on kr 'install -d -m 0700 /root/old && cp /etc/xogta/keyring/kek /etc/xogta/keyring/kek-restricted /root/old/'
as_written move /work
# old_keks <version> <version>...: a dump of now, in a server beside the vault's, and the old copy of the
# hex files: which versions' rows these open. It says "<version> <rows that opened of those tried>".
old_keks() {
	on kr 'set -e; cd /tmp; trap "pg_dropcluster --stop 17 scratch >/dev/null 2>&1; rm -f /root/d /root/scratch-dsn" EXIT
		su postgres -c "pg_dump -Fc keyring" >/root/d; pg_createcluster 17 scratch -p 5555 >/dev/null; pg_ctlcluster 17 scratch start
		printf "CREATE ROLE keyvault_app LOGIN SUPERUSER PASSWORD \047x\047;\nCREATE DATABASE keyring OWNER keyvault_app;\n" | su postgres -c "psql -p 5555 -q -v ON_ERROR_STOP=1"; su postgres -c "pg_restore -p 5555 --exit-on-error -d keyring" </root/d
		(umask 077; echo "postgres://keyvault_app:x@localhost:5555/keyring?sslmode=disable" >/root/scratch-dsn)
		ARTIO_KEYRING_DSN_FILE=/root/scratch-dsn ARTIO_KEYRING_KEK_FILE=/root/old/kek ARTIO_KEYRING_KEK_RESTRICTED_FILE=/root/old/kek-restricted \
			/opt/xogta/keyring/current/bin/artio-keyringd -require-secret-files -kek-version 1 -check-keks 2>&1 || true' >"$W/old-keks"
}
old_keks
grep -q '"kind":"operational","version":1,"rows_tried":\([1-9][0-9]*\),"rows_opened":\1' "$W/old-keks" || { cat "$W/old-keks" >&2; die "a dump made after forget does not open with the old copy of the KEKs: say something else in docs/ESTATE.md"; }
ok "an old copy of the KEKs opens a dump that was made after forget: the KMS has the same ones"
for v in keyring custody; do on op 'cat /work/estate-state/fence-audit.log' | grep -q "key-custody $v forget: done" || die "the operator's log has no $v forget"; done
on kr '! ls /etc/xogta/keyring/kek* 2>/dev/null && ! ls -d /run/xogta/key-custody* 2>/dev/null' || die "a hex KEK or a lent login is left on kr"
on cu '! ls -d /run/xogta/key-custody* /run/xogta/kv-reader 2>/dev/null' || die "a lent login is left on cu"
on op '! grep -rlE "^VAULT_(ROLE_ID|SECRET_ID_FILE)=" /work/estate-state/*/copy-* && ! find /work/estate-state -name secret-id | grep .' || die "the copy has a login to the KMS"
if estate key-custody custody back; then die "went back to keys that were deleted"; fi
must verify
all_there "after move and forget"; new_ones 3 "after move and forget"
# An install of 1.0.0.103 over it: the lines of its custody role that make keys, as they stand in
# it, with the credential that it would have.
on op 'cat /work/estate-state/cu/vault-operator.env' | on cu 'set -a; . /dev/stdin; set +a
	export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/etc/xogta/tls/ca.pem
	VAULT_TOKEN=$(printf %s "$VAULT_INSTALLER_SECRET_ID" | vault write -field=token auth/approle/login role_id="$VAULT_INSTALLER_ROLE_ID" secret_id=-); export VAULT_TOKEN
	rand_hex() { openssl rand -hex "$1"; }
vault kv metadata get secret/tokenization/k_index >/dev/null 2>&1 ||
	vault kv put secret/tokenization/k_index key="$(rand_hex 32)" >/dev/null
vault kv metadata get secret/tokenization/dek >/dev/null 2>&1 ||
	vault kv put secret/tokenization/dek key="$(rand_hex 32)" >/dev/null
	for k in k_index dek; do
		[ "$(vault kv metadata get -format=json secret/tokenization/$k | jq "[.data.versions[] | select(.destroyed | not)] | length")" = 0 ] || { echo "$k has a version again"; exit 1; }
		! vault kv put secret/tokenization/$k key=x >/dev/null 2>&1 || { echo "$k can be written"; exit 1; }
	done' || die "an install of 1.0.0.103 would make keys after forget"
ok "after forget the KV takes no new key, from 1.0.0.103's install either"
[ "$(sql "SELECT bool_or(has_table_privilege('tok_app', t, 'INSERT, UPDATE, DELETE')) OR has_column_privilege('tok_app', 'key_version', 'retired', 'INSERT, UPDATE') FROM unnest(ARRAY['custody_vault','index_key_check']) t")" = f ] ||
	die "the services' role may write which vault this is, or that a key was retired"
on kr 'mv /etc/xogta/keyring-kms.env /root/'; on cu 'mv /etc/xogta/custody-kms.env /root/'
ONLY=kr refuses "an install without the file that says so, for the keyring" "No KEK was made" install
ONLY=cu refuses "the same for custody" "is missing. Restore it" install
on kr 'ls /etc/xogta/keyring/kek* 2>/dev/null' && die "a KEK was made"
on kr 'mv /root/keyring-kms.env /etc/xogta/'; on cu 'mv /root/custody-kms.env /etc/xogta/'
was=$(on kr 'cat /etc/xogta/keyring-db.env'; on cu 'grep PG_APP_PASS /etc/xogta/custody-pg.env')
as_written new-password /work "1i\\
KR=$NET.11 CU=$NET.13
p"
must install # all four hosts
all_there "after an install over it"
now=$(on kr 'cat /etc/xogta/keyring-db.env'; on cu 'grep PG_APP_PASS /etc/xogta/custody-pg.env'); [ "$(printf '%s\n' "$was" "$now" | grep PASS | sort -u | wc -l)" -eq 4 ] || die "the logins of the vaults' databases have no new passwords"
ok "both logins have a new password, as docs/ESTATE.md says"
# A power cut in the first upgrade with the keys in a KMS, when the upper directory was root's and the ones in it not yet.
he_stops; old_rights; must push # which an upgrade begins with
on kr 'chown root:keyvault /etc/xogta/keyring; chmod 0750 /etc/xogta/keyring'; on cu 'chown root:tok /etc/xogta/custody; chmod 0750 /etc/xogta/custody'
docker kill "$N-kr" "$N-cu" >/dev/null; docker start "$N-kr" "$N-cu" >/dev/null; sleep 20; settled
all_there "a power cut between two levels, and nobody ran the install again"
# A login to a KMS is taken over as estate.sh gave it. (At the start after the cut the unit has set the rights already.)
[ "$(on kr "stat -c '%U:%G %a' $K $K/identity/kms.env" | paste -sd' ' -)" = "root:keyvault 750 root:keyvault 440" ] || die "a start of the keyring does not set the rights in its key set"
old_rights
on kr "runuser -u keyvault -- sh -c 'chmod u+w $K/identity/kms.env; sed -i s,^VAULT_ADDR=.*,VAULT_ADDR=https://$NET.15:8200, $K/identity/kms.env'"
ONLY=kr refuses "an install with a login to another KMS than was given" "is not as it is in the directory of your KMSs" install
grep -q "$K/identity/kms.env\|/identity/kms.env" "$W/out" || die "it does not name the file"
must key-custody keyring identity vault-a
ONLY="kr cu" must install
[ "$(on kr "stat -c '%U:%G %a' $K $K/set.json $K/identity/kms.env $K/identity/secret-id" | paste -sd' ' -)" = "root:keyvault 750 root:keyvault 440 root:keyvault 440 keyvault:keyvault 400" ] || die "the rights in the key set: $(on kr "ls -lR $K")"
all_there "and the install after it"
at_work
# A login that is none opens nothing, and the next one that is given takes its place.
on kr "runuser -u keyvault -- sh -c 'chmod u+w $K/identity/secret-id; echo @/etc/outside/file >$K/identity/secret-id'"
if estate key-custody keyring check; then die "a login that is none opens the keys"; fi
outside "a login that the service changed"
# Renewed logins.
for who in keyring custody-hmac custody-vault; do vk a write -f -field=secret_id "auth/approle/role/$who/secret-id" | on op "cat >/work/estate-kms/vault-a/$who/secret-id"; done
for v in keyring custody; do must key-custody $v identity vault-a; done
[ "$(on kr "cat $K/identity/secret-id")$(on cu "cat $C/identity/k_index/secret-id $C/identity/dek/secret-id")" = "$(on op 'cd /work/estate-kms/vault-a; cat keyring/secret-id custody-hmac/secret-id custody-vault/secret-id')" ] || die "the hosts do not have the renewed logins"
all_there "with renewed logins"
for v in keyring custody; do must key-custody $v rewrap; done
all_there "every key wrapped again"; outside "moved, forgotten and wrapped again"

say "a rotation"
must key-custody keyring add operational; must key-custody custody add dek
on kr "test -s $K/operational.2" && on cu "test -s $C/dek.2 && grep -q -- '-current-dek 2' /etc/xogta/custody-kms.env" || die "a new key is not there, or not in use"
new_ones 4 "under new keys"
old_keks
# That it opens those of version 1 was shown above. With one of version 2 there, it does not even begin.
grep -q "a row is recorded under the operational KEK version 2, above this vault's current version 1: the newer KEK is missing here" "$W/old-keks" ||
	{ cat "$W/old-keks" >&2; die "what the old copy of the KEKs opens of a dump made under new ones"; }
ok "  and of a dump made under a new KEK it opens nobody who is under that one"
refuses "removing a DEK that cards are under" "still need" key-custody custody remove dek.1
must key-custody custody reseal; must key-custody custody remove dek.1
[ "$(sql "SELECT string_agg(version || retired::text, ',' ORDER BY version) FROM key_version WHERE kind = 'dek'")" = 1true,2false ] || die "the database does not say that dek.1 was retired"
[ "$(sql "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'tok_keys'")" = f ] || die "the login that may retire a key is still good"
all_there "dek.1 removed"

say "to the second KMS"
refuses "a move that nobody approved" "nothing was moved" key-custody keyring switch vault-b approval
# The connection breaks while the vault host works, which it does for as long as the new KMS
# says nothing.
as_written request /work 1p
docker exec "$N-op" cp /work/estate-state/kr/request-keyring-switch /approver/a/
as_written approve-switch /approver/a 1,3p
docker exec "$N-op" cp /approver/a/approval-keyring /work/
docker pause "$N-kms-b" >/dev/null
(quietly; estate key-custody keyring switch vault-b approval-keyring) & cut=$!
# Not before the vault's program asks the new KMS: cut earlier, the command ends at the first thing it says, with nothing
# changed, and that is what the log says then.
on kr 'for i in $(seq 300); do ! pgrep -f "[a]rtio-keyringd key-set switch" >/dev/null || exit 0; sleep 0.2; done; exit 1' || die "the switch did not begin"
on op 'pkill -9 -f "[s]sh .*key-custody.sh switch"' || die "there was no connection to break"
if wait "$cut"; then die "a switch whose connection broke says that it went through"; fi
on op 'tail -n 1 /work/estate-state/fence-audit.log' | grep -q "NOT KNOWN how it ended" || die "the log does not say that it is not known"
refuses "a second command while the first one still runs on the host" "at work on kr" key-custody keyring back
refuses "an install beside it" "Nothing has been installed" install
refuses "clearing it" "nothing was cleared" key-custody keyring clear
docker unpause "$N-kms-b" >/dev/null
on kr 'for i in $(seq 600); do pgrep -f "[k]ey-custody.sh switch" >/dev/null || exit 0; sleep 0.2; done; exit 1' || die "the switch does not end"
must key-custody keyring clear; must status
# What a full /run leaves, and something that a command started and that outlives it.
on kr 'mkdir /run/xogta/key-custody-keyring'
refuses "a command while the lock says nothing of its owner" "it does not say whose" key-custody keyring back
refuses "an install then" "Nothing has been installed" install
must key-custody keyring clear
on kr '[ ! -e /run/xogta/key-custody-keyring ] && mkdir /run/xogta/key-custody-keyring && echo "0a1b test now" >/run/xogta/key-custody-keyring/owner
	KEY_CUSTODY_LOCK=0a1b setsid sleep 600 >/dev/null 2>&1 </dev/null &'
refuses "clearing it while something of that command runs" "STILL RUNNING" key-custody keyring clear
on kr 'pkill -f "^sleep 600"'; must key-custody keyring clear
on kr '[ ! -e /run/xogta/key-custody-keyring ]' || die "clear says that it is gone, and it is there"
[ "$(kms_of kr keyring current)" = vault-a ] || must key-custody keyring back
must key-custody keyring check
all_there "a switch whose connection broke, cleared"
switched; must verify; must status
grep -q 'keys: in the previous KMS vault-a as well, last proved 2' "$W/out" || die "status does not say what the previous KMS is"
all_there "on the second KMS"; new_ones 5 "on the second KMS"

say "the new KMS held to ransom"
docker pause "$N-kms-b" >/dev/null
all_there "while it is down"
waited "back, with the new KMS down" as_written ransomware /work
docker unpause "$N-kms-b" >/dev/null
[ "$(kms_of kr keyring current)$(kms_of cu custody current)" = vault-avault-a ] || die "the vaults are not back on the first KMS"
all_there "back on the first KMS"; new_ones 6 "back on the first KMS"
switched; all_there "on the second KMS once more"
fi

if in_part outage; then
if [ -n "$PART" ]; then
	say "the short way to the second KMS"
	right a; as_written move /work; switched; all_there "on the second KMS"
fi
say "both KMSs down"
docker pause "$N-kms-a" "$N-kms-b" >/dev/null
P=$(pids)
must promote keyring; must promote custody
all_there "after a failover"; new_ones 7 "after a failover"
docker stop -t 3 "$N-kr-sb" >/dev/null # the primary's host is lost
must promote keyring --old-primary-is-down=powered-off
all_there "after losing the primary's host"
docker start "$N-kr-sb" >/dev/null; sleep 8
must rejoin keyring; must promote custody
all_there "after rejoin and failback"; new_ones 8 "after rejoin and failback"
[ "$P" = "$(pids)" ] || die "a process that holds a key was restarted: $P became $(pids)"
ok "the three processes that hold a key are the ones that were there"
docker restart -t 5 "$N-kr" "$N-cu" >/dev/null
sleep 90
for u in kr:xogta-artio-keyringd cu:xogta-tok-hmacsvc; do
	on "${u%%:*}" "journalctl -b -u ${u#*:} -o cat --no-pager | grep -c 'the KMS did not answer' >/dev/null" || die "${u#*:} is not waiting for the KMS"
done
if (quietly; opens customer:1 "$A" first x) 2>/dev/null; then die "the keyring serves without having been given its keys"; fi
ok "both hosts restarted: the services wait for the KMS, and serve nothing"
docker unpause "$N-kms-a" "$N-kms-b" >/dev/null
for i in $(seq 1 120); do (quietly; opens customer:1 "$A" first x; known x) 2>/dev/null && break; sleep 1; done
at_work
all_there "both hosts restarted in the outage, ${i}s after it ended, without anyone"

say "each vault host lost, and replaced by an empty one"
replace() { # replace <host> <address> <steps in docs/ESTATE.md> <vault>
	docker rm -f -v "$N-$1" >/dev/null
	as_written "$3" /work 1p
	box "$1" "$2"
	for _ in $(seq 1 60); do on "$1" 'systemctl is-system-running --wait' >/dev/null 2>&1 && break; sleep 1; done
	on "$1" "echo '$key' >/root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; systemctl enable --now ssh >/dev/null 2>&1"
	docker exec "$N-op" sh -c "ssh-keygen -R $NET.$2 >/dev/null 2>&1; ssh -o StrictHostKeyChecking=accept-new root@$NET.$2 true"
	ONLY=$1 must push
	ONLY=$1 refuses "installing the replaced $1 as if it were new" "estate.sh restore $4" install
	refuses "and all of the estate" "estate.sh restore $4" install
	docker cp -q "$W/${1}.sh" "$N-$1:/root/ask.sh"
}
replace kr 11 lost-host keyring
on op 'mv /work/estate-kms/vault-b/keyring /root/login'
refuses "a restore without the vault's login" "Nothing has been changed" restore keyring
on op 'mkdir /work/estate-kms/vault-b/keyring; cp /root/login/* /work/estate-kms/vault-b/keyring/; echo wrong >/work/estate-kms/vault-b/keyring/secret-id'
refuses "and with one that opens nothing" "Nothing has been changed" restore keyring
on kr '! ls -d /etc/xogta/keyring /etc/xogta/keyring-kms.env /etc/xogta/restor* 2>/dev/null' || die "a restore that was refused left something"
on op 'cp /root/login/secret-id /work/estate-kms/vault-b/keyring/'
as_written lost-host /work '2,$p'
refuses "restoring over it" "has a keyring already" restore keyring
on kr 'f=/etc/xogta/keyring/restricted-capability; test -s $f' || die "the capability was not restored"
all_there "the keyring host replaced"
docker pause "$N-kms-b" >/dev/null
replace cu 13 lost-host-previous custody
refuses "a restore through a KMS that is down" "restore custody --through=previous" restore custody
as_written lost-host-previous /work '2,$p'
docker unpause "$N-kms-b" >/dev/null
[ "$(kms_of cu custody current)$(kms_of kr keyring current)" = vault-avault-b ] || die "custody is not on the previous KMS"
on cu '. /etc/xogta/custody-runtime.env; export VAULT_ADDR VAULT_CACERT; test -n "$(vault status -format=json | jq -r .initialized)"' &&
	on op 'cat /work/estate-state/cu/vault-operator.env' | on cu 'set -a; . /dev/stdin; set +a; export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/etc/xogta/tls/ca.pem
	VAULT_TOKEN=$(printf %s "$VAULT_INSTALLER_SECRET_ID" | vault write -field=token auth/approle/login role_id="$VAULT_INSTALLER_ROLE_ID" secret_id=-); export VAULT_TOKEN
	for k in k_index dek; do vault kv metadata get secret/tokenization/$k >/dev/null || exit 1; done' || die "the new Vault of the replaced host does not say that its keys are elsewhere: 1.0.0.103 would make new ones"
at_work
all_there "the custody host replaced, with its KMS down"; new_ones 9 "both hosts replaced"

say "the first KMS given up"
as_written request /work 2p
docker exec "$N-op" sh -c 'cp /work/estate-state/cu/request-custody-switch /approver/a/'
as_written approve-switch /approver/a '4,$p'
docker exec "$N-op" sh -c 'cp /approver/a/approval-custody /work/'
as_written switch /work '3,$p'
as_written request-retire /work
docker exec "$N-op" sh -c 'cp /work/estate-state/kr/request-keyring-retire /work/estate-state/cu/request-custody-retire /approver/a/'
as_written approve-retire /approver/a
docker exec "$N-op" sh -c 'cp /approver/a/approval-* /work/'
as_written retire /work
docker rm -f -v "$N-kms-a" >/dev/null
if estate key-custody keyring back; then die "went back to a KMS that was retired"; fi
on kr 'systemctl restart xogta-artio-keyringd'; on cu 'systemctl restart xogta-tok-hmacsvc xogta-tok-vaultsvc xogta-tok-tokenize xogta-tok-gateway'; settled
must verify; outside "to a second KMS, two failovers, and both hosts replaced"
all_there "without the first KMS"; new_ones 10 "without the first KMS"

say "a cloud's KMS, simulated"
if [ -z "${CLOUDFAKE:-}" ]; then echo "NOT TESTED: CLOUDFAKE names no server (see the head of this script)"; else
	# On the vault host itself: a cloud's address is taken only as the vendor's own, or here.
	on kr 'mkdir -m 0700 /fake'; docker cp -q "$CLOUDFAKE" "$N-kr:/fake/server"
	on kr 'cat >/fake/grants' <<'G'
keyring keyring-operational open
keyring keyring-restricted open
custodian keyring-operational create
custodian keyring-restricted create
approver approver create
approver approver open
G
	docker exec -d -e CLOUDFAKE_DIR=/fake -e CLOUDFAKE_KMS=google "$N-kr" sh -c "exec /fake/server -test.run '^TestServe\$' -test.timeout 0 >/fake/log 2>&1"
	on kr 'for i in $(seq 100); do [ ! -e /fake/ready ] || exit 0; sleep 0.1; done; cat /fake/log; exit 1' || die "the simulated cloud is not up"
	# Its logins as docs/ESTATE.md has them: the files beside kms.env, by their names.
	on kr 'for who in keyring custodian approver; do mkdir -m 0700 "/fake/$who"; while IFS="=" read -r k v; do
		case $v in /* ) cp "$v" "/fake/$who/$(basename "$v")"; v=@$(basename "$v") ;; esac; echo "$k=$v"; done <"/fake/$who.env" >"/fake/$who/kms.env"; done
		find /fake/keyring /fake/custodian /fake/approver -type f -exec chmod 0400 {} +'
	on op 'cat /usr/local/bin/tok-keys' | on kr 'cat >/fake/tok-keys; chmod +x /fake/tok-keys'
	# An address on this machine is refused for a cloud, but where a test says so.
	on kr 'echo ARTIO_ALLOW_LOOPBACK_HTTP=1 >>/etc/xogta/keyring.env'
	on kr 'cd /fake; ARTIO_ALLOW_LOOPBACK_HTTP=1 ./tok-keys set approver-new -kms gcp-kms -kms-key approver -identity ./approver -approver-key ./approver.key >approver.pub'
	on op 'mkdir -m 0700 /work/estate-kms/cloud'; on kr 'tar -C /fake -cf - keyring custodian approver.pub' | on op 'tar -C /work/estate-kms/cloud -xf -'
	docker exec -i "$N-op" sh -c 'cat >/work/estate-kms/cloud/kms.conf' <kms-examples/gcp-kms/kms.conf
	must key-custody keyring request cloud
	on op 'cp /work/estate-state/kr/request-keyring-switch /approver/b/'
	limited 60 "the approver of vault-b" -w /approver/b "$N-op" -- bash -euc 'tok-keys set approve -kms vault-transit -kms-key transit/approver -identity ./login \
		-approver-key ./approver.key -request request-keyring-switch >/work/approval-cloud' < <(yes yes 2>/dev/null) 2>"$W/out" || die "the approver of vault-b did not sign"
	must key-custody keyring switch cloud approval-cloud; must key-custody keyring check
	[ "$(kms_of kr keyring current)" = cloud ] || die "the keyring is not on the cloud's KMS"
	on kr 'systemctl restart xogta-artio-keyringd'; settled
	on kr 'journalctl -u xogta-artio-keyringd -n 30 -o cat --no-pager | grep "\"kms\":\"gcp-kms\"" | grep -q "\"outcome\":\"ok\""' || die "the keyring did not open its keys through the cloud's KMS"
	must verify
	all_there "on a simulated cloud's KMS, and restarted"; new_ones 11 "on a simulated cloud's KMS"
	must key-custody keyring back
	[ "$(kms_of kr keyring current)" = vault-b ] || die "the keyring is not back"
	all_there "back from it"
	on kr ': >/fake/stop; for i in $(seq 100); do pgrep -f /fake/server >/dev/null || break; sleep 0.1; done; tail -n 1 /fake/log | grep -q PASS' || die "the simulated cloud was asked something that the vendor's documentation does not have: $(on kr 'tail -n 20 /fake/log')"
fi
fi
say "passed"
