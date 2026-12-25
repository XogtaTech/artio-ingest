#!/bin/sh
# What somebody left in the object store while its ports were open must not
# work after an install, and nobody on the target but root and the store
# itself may leave anything there again.
#
#   sudo release/estate/test/target-upgrade-test.sh
#
# The store runs as 1.0.0.103 ran it, an administrator, a policy and a
# lifecycle are planted from another host's address, the role's own steps
# close it, and the store runs as the role runs it now. Real SeaweedFS, the
# release the role pins (about 50 MB, downloaded, or WEED=<binary>). Needs what
# target-ports-test.sh needs, and nftables. It writes /etc/seaweedfs, as the role
# does, and removes it: for a throwaway machine.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROLE=$HERE/../roles/target
if [ "${1:-}" != store ]; then
	[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
	T=$(mktemp -d); chmod 755 "$T"; export T
	trap 'ip netns pids artio-store 2>/dev/null | xargs -r kill 2>/dev/null; sleep 1; ip netns del artio-store 2>/dev/null; ip netns del artio-other 2>/dev/null; rm -rf "$T" /tmp/seaweedfs-*.sock /etc/seaweedfs' EXIT
	if [ -z "${WEED:-}" ]; then
		arch=$(uname -m); case $arch in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
		tag=$(sed -n 's/^\t\ttag=\([0-9.]*\)$/\1/p' "$ROLE/setup.sh"); want=$(sed -n "s/^\t\t\t$arch ) want=\([0-9a-f]*\) ;;/\1/p" "$ROLE/setup.sh")
		curl -fsSL --retry 3 -o "$T/weed.tgz" "https://github.com/seaweedfs/seaweedfs/releases/download/$tag/linux_$arch.tar.gz"
		echo "$want  $T/weed.tgz" | sha256sum -c --quiet
		tar xzf "$T/weed.tgz" -C "$T" weed; WEED=$T/weed
	fi
	[ ! -e /etc/seaweedfs ] || { echo "there is an /etc/seaweedfs here already" >&2; exit 2; }
	export WEED
	ip netns add artio-store; ip netns add artio-other
	ip link add store0 netns artio-store type veth peer name other0 netns artio-other
	ip -n artio-store addr add 10.99.1.1/24 dev store0; ip -n artio-other addr add 10.99.1.2/24 dev other0
	for n in store other; do ip -n "artio-$n" link set lo up; ip -n "artio-$n" link set "${n}0" up; done
	ip netns exec artio-store sh "$0" store
	exit $?
fi

THIS_BIND_IP=10.99.1.1 STORE_USER=games SOMEBODY=daemon
DATA=$T/store MASTER_PORT=9333 VOLUME_PORT=8080 S3_PORT=9000 METRICS_PORT=9327 BUCKET=landing S3_ACCESS_KEY=ESTATE S3_SECRET_KEY=estate-secret
STORE_LOG=$T/found.log
export DATA MASTER_PORT VOLUME_PORT S3_PORT METRICS_PORT BUCKET S3_ACCESS_KEY S3_SECRET_KEY THIS_BIND_IP STORE_USER STORE_LOG
mkdir -p "$DATA/data" "$DATA/conf" "$DATA/logs"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=store -addext "subjectAltName=IP:$THIS_BIND_IP" \
	-keyout "$DATA/conf/tls.key" -out "$DATA/conf/tls.crt" 2>/dev/null
eval "$(sed -n '/^cat >"$DATA\/conf\/s3.json"/,/^EOF$/p' "$ROLE/setup.sh")"
printf '{"identities":[{"name":"estate","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Read","Write","List","Tagging","Admin"]}]}' \
	$S3_ACCESS_KEY $S3_SECRET_KEY >"$DATA/conf/s3-old.json"
chown -R $STORE_USER "$DATA"
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
other() { ip netns exec artio-other "$@"; }
code() { curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "$@" 2>/dev/null || true; }
as() { other curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --aws-sigv4 aws:amz:us-east-1:s3 --user "$1" -X "$2" "https://$THIS_BIND_IP:9000$3" ${4:+-T "$4"} 2>/dev/null || true; }
somebody() { runuser -u $SOMEBODY -- "$@"; } # an ordinary user of the target
weed_shell() { printf '%s\n' "$2" | timeout 30 "$WEED" shell -master "$1:9333" 2>/dev/null; }
writes() { for _ in $(seq 1 45); do [ "$(as ESTATE:estate-secret PUT /landing/w "$T/x")" = 200 ] && return 0; sleep 2; done; tail -5 "$T/out" >&2; return 1; }
stop() { kill "$run_pid"; while pgrep -f "$T/store/data" >/dev/null; do sleep 1; done; }
# An identity as the store keeps it.
echo '{"name":"intruder","credentials":[{"access_key":"INTRUDER","secret_key":"intruder-secret","status":"Active"}],"actions":["Admin"]}' >"$T/x"; chmod 644 "$T/x"

# As 1.0.0.103 ran it.
runuser -u $STORE_USER -- "$WEED" -logdir="$DATA/logs" server -dir="$DATA/data" -ip=$THIS_BIND_IP -master.port=9333 -volume.max=0 \
	-volume.port=8080 -s3 -s3.port=9000 -s3.config="$DATA/conf/s3-old.json" -s3.cert.file="$DATA/conf/tls.crt" \
	-s3.key.file="$DATA/conf/tls.key" -metricsPort=9327 >"$T/out" 2>&1 & run_pid=$!
for _ in $(seq 1 30); do weed_shell $THIS_BIND_IP "s3.bucket.create -name landing" >/dev/null || true; weed_shell $THIS_BIND_IP s3.bucket.list | grep -q landing && break; sleep 2; done
writes
echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":["s3:*"],"Resource":["arn:aws:s3:::landing","arn:aws:s3:::landing/*"]}]}' >"$T/policy"
echo '<LifecycleConfiguration><Rule><ID>x</ID><Filter><Prefix></Prefix></Filter><Status>Enabled</Status><Expiration><Days>1</Days></Expiration></Rule></LifecycleConfiguration>' >"$T/lifecycle"
chmod 644 "$T/policy" "$T/lifecycle"
cp "$T/x" "$T/intruder.json"
other curl -s -F "file=@$T/intruder.json" "http://$THIS_BIND_IP:8888/etc/iam/identities/intruder.json" -o /dev/null
weed_shell $THIS_BIND_IP "fs.mkdir /etc/iam/groups" >/dev/null
as ESTATE:estate-secret PUT '/landing?policy' "$T/policy" >/dev/null; as ESTATE:estate-secret PUT '/landing?lifecycle' "$T/lifecycle" >/dev/null
key_before=$(other curl -s "http://$THIS_BIND_IP:8888/etc/iam/sts_signing_key" | sha256sum)
sleep 3
[ "$(as INTRUDER:intruder-secret GET '/landing?list-type=2') $(other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing?list-type=2")" = "200 200" ] ||
	{ echo "FAIL nothing was planted, so nothing is tested"; exit 1; }
stop

# The role's steps, those it has.
# shellcheck disable=SC1091 # beside this test, functions only
. "$HERE/../lib.sh"
if command -v store_internal_tls >/dev/null 2>&1; then store_internal_tls "$DATA/conf/internal" $STORE_USER; fi
if command -v store_fence >/dev/null 2>&1; then store_fence $STORE_USER "$T/store.nft" 10.99.1.9; fi
if [ -r "$ROLE/store-close.sh" ]; then
	mkdir -p "$T/role"; cp "$ROLE/store-close.sh" "$HERE/../lib.sh" "$T/role/"
	sh "$T/role/store-close.sh" close >"$T/said" 2>&1 || { cat "$T/said"; echo "FAIL store-close.sh"; exit 1; }
fi
start() {
	run=$(sed -n '/^ExecStart=\/usr\/local\/bin\/weed/,/[^\\]$/p' "$ROLE/setup.sh" | sed 's/^ExecStart=\/usr\/local\/bin\/weed//; s/\\$//' | tr '\n' ' ')
	eval "runuser -u $STORE_USER -- \"$WEED\" $run" >"$T/out" 2>&1 & run_pid=$!
	writes
}
start
at=127.0.0.1; ss -ltnH | grep -q "127.0.0.1:9333" || at=$THIS_BIND_IP

check "the planted administrator is one no more" "$(as INTRUDER:intruder-secret GET '/landing?list-type=2')" 403
check "the planted policy lets nobody in" "$(other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing?list-type=2")" 403
check "the estate's own credentials work" "$(as ESTATE:estate-secret GET /landing/w)" 200
check "nothing is left on the bucket, the lifecycle that would empty it included" \
	"$(weed_shell $at 'fs.meta.cat /buckets/landing' >"$T/meta"; grep -c '"name": *"landing"' "$T/meta" || true) $(grep -c 's3-bucket' "$T/meta" || true)" "1 0"
check "the signing key is another" "$([ "$(curl -s "http://$at:8888/etc/iam/sts_signing_key" | sha256sum)" = "$key_before" ] && echo same || echo another)" another
check "what was found is named" "$(grep -c 'set aside .*/identities/intruder.json\|set aside the policy of the bucket landing\|set aside the lifecycle of the bucket landing' "$T/said" 2>/dev/null || true)" 3
check "an empty folder is not" "$(grep -c 'set aside .*/groups' "$T/said" 2>/dev/null || true)" 0
check "and logged, with no secret" "$(grep -c 'set aside' "$T/found.log" 2>/dev/null || true) $(cat "$T/said" "$T/found.log" 2>/dev/null | grep -c intruder-secret || true)" "3 0"
from=$(sed -n 's/.*set aside \/etc\/iam\/identities\/intruder.json, as \(.*\)$/\1/p' "$T/said" 2>/dev/null | head -1)
weed_shell $at "fs.mv ${from:-/none} /etc/iam/identities/intruder.json" >/dev/null || true; sleep 6
check "somebody who meant it can put it back" "$([ -n "$from" ] && as INTRUDER:intruder-secret GET '/landing?list-type=2')" 200
weed_shell $at "fs.rm /etc/iam/identities/intruder.json" >/dev/null || true

# An ordinary user of the target.
sed 's/INTRUDER/LOCAL/g; s/intruder"/local"/' "$T/x" >"$T/local"; chmod 644 "$T/local"
somebody curl -s -F "file=@$T/local" "http://$at:8888/etc/iam/identities/local.json" -o /dev/null -m 5 2>/dev/null || true
sleep 6
check "a user of the target makes no administrator through the filer" "$(as LOCAL:intruder-secret GET '/landing?list-type=2')" 403
open=""
for a in 127.0.0.1 ::1 $THIS_BIND_IP; do for p in 8080 8888 9333 9327 18080 18888 19000 19333; do
	if somebody python3 -c "import socket; socket.create_connection(('$a', $p), 2)" 2>/dev/null; then open="$open $a:$p"; fi
done; done
check "and reaches none of the store's parts, on IPv4, IPv6 or the estate address" "$open" ""
check "S3 answers him, as it does everybody" "$(somebody curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing" 2>/dev/null)" 403
check "root still does" "$(code "http://$at:8888/buckets/")" 200
check "a host that does not scrape does not reach the metrics, and Go's profiler with them" "$(other curl -s -o /dev/null -w '%{http_code}' -m 3 "http://$THIS_BIND_IP:9327/debug/pprof/" 2>/dev/null || true)" 000
check "the store's sockets are in a /tmp of its own" "$(sed -n '/^install_unit xogta-seaweedfs.service/,/^EOF$/p' "$ROLE/setup.sh" | grep -c '^PrivateTmp=true$')" 1
check "and the store does not start without the fence" "$(sed -n '/^install_unit xogta-seaweedfs.service/,/^EOF$/p' "$ROLE/setup.sh" | grep -c '^ExecStartPre=+/usr/sbin/nft -f /etc/xogta/store.nft$')" 1
[ "$fails" = 0 ] || exit 1
