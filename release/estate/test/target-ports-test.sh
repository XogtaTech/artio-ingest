#!/bin/sh
# The target's object store as another host of the estate meets it. With no
# credential the filer listed, changed and deleted what S3 guards, and S3's own
# gRPC port answered.
#
#   sudo release/estate/test/target-ports-test.sh
#
# It runs the command that the target role writes into the store's unit, with
# the SeaweedFS release the role pins (about 50 MB, downloaded), in a network
# namespace of its own, and asks from a second one. Needs root, Linux,
# iproute2, curl 8 or 7.75, openssl and python3.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROLE=$HERE/../roles/target/setup.sh
if [ "${1:-}" != store ]; then
	[ "$(id -u)" = 0 ] || { echo "run it as root" >&2; exit 2; }
	T=$(mktemp -d); export T
	trap 'ip netns pids artio-store 2>/dev/null | xargs -r kill 2>/dev/null; sleep 1; ip netns del artio-store 2>/dev/null; ip netns del artio-other 2>/dev/null; rm -rf "$T"' EXIT
	if [ -z "${WEED:-}" ]; then
		arch=$(uname -m); case $arch in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; esac
		tag=$(sed -n 's/^\t\ttag=\([0-9.]*\)$/\1/p' "$ROLE"); want=$(sed -n "s/^\t\t\t$arch ) want=\([0-9a-f]*\) ;;/\1/p" "$ROLE")
		curl -fsSL --retry 3 -o "$T/weed.tgz" "https://github.com/seaweedfs/seaweedfs/releases/download/$tag/linux_$arch.tar.gz"
		echo "$want  $T/weed.tgz" | sha256sum -c --quiet
		tar xzf "$T/weed.tgz" -C "$T" weed; WEED=$T/weed
	fi
	export WEED
	ip netns add artio-store; ip netns add artio-other
	ip link add store0 netns artio-store type veth peer name other0 netns artio-other
	ip -n artio-store addr add 10.99.1.1/24 dev store0; ip -n artio-other addr add 10.99.1.2/24 dev other0
	for n in store other; do ip -n "artio-$n" link set lo up; ip -n "artio-$n" link set "${n}0" up; done
	ip netns exec artio-store sh "$0" store
	exit $?
fi

THIS_BIND_IP=10.99.1.1
# What the role sets before it writes the unit.
DATA=$T MASTER_PORT=9333 VOLUME_PORT=8080 S3_PORT=9000 METRICS_PORT=9327 BUCKET=landing S3_ACCESS_KEY=ESTATE S3_SECRET_KEY=estate-secret
SEAWEEDFS_CONF_DIR=$T/.seaweedfs HOME=$T
export HOME SEAWEEDFS_CONF_DIR DATA MASTER_PORT VOLUME_PORT S3_PORT METRICS_PORT BUCKET S3_ACCESS_KEY S3_SECRET_KEY THIS_BIND_IP
mkdir -p "$T/data" "$T/conf" "$T/logs"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=store -addext "subjectAltName=IP:$THIS_BIND_IP" \
	-keyout "$T/conf/tls.key" -out "$T/conf/tls.crt" 2>/dev/null
# shellcheck disable=SC1091 # beside this test, functions only
. "$HERE/../lib.sh"
eval "$(sed -n '/^put_file "$DATA\/conf\/s3.json"/,/^EOF$/p' "$ROLE" | sed 's/ seaweed:seaweed / root:root /')"; [ -s "$DATA/conf/s3.json" ] || { echo "FAIL the role's lines for s3.json are gone"; exit 1; }
if command -v store_internal_tls >/dev/null 2>&1; then store_internal_tls "$T/conf/internal" root; fi
run=$(sed -n '/^ExecStart=\/usr\/local\/bin\/weed/,/[^\\]$/p' "$ROLE" | sed 's/^ExecStart=\/usr\/local\/bin\/weed//; s/\\$//' | tr '\n' ' ')
eval "\"$WEED\" $run" >"$T/out" 2>&1 &

fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
other() { ip netns exec artio-other "$@"; } # as another host of the estate
code() { other curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "$@" 2>/dev/null || true; }
signed() { code --aws-sigv4 aws:amz:us-east-1:s3 --user "$1" "https://$THIS_BIND_IP:9000$2" -X "$3" ${4:+-T "$4"}; }
E=ESTATE:estate-secret

for _ in $(seq 1 60); do [ "$(code "https://$THIS_BIND_IP:9000/")" = 403 ] && break; sleep 1; done
master=127.0.0.1; ss -ltnH | grep -q "127.0.0.1:9333" || master=$THIS_BIND_IP
for _ in 1 2 3 4 5 6 7 8 9 10; do
	printf 's3.bucket.create -name landing\ns3.bucket.create -name elsewhere\n' | timeout 30 "$WEED" shell -master $master:9333 >/dev/null 2>&1 || true
	printf 's3.bucket.list\n' | timeout 30 "$WEED" shell -master $master:9333 2>/dev/null | grep -q elsewhere && break; sleep 2
done
check "it reports to nobody" "$(grep -c 'Reporting anonymous cluster statistics' "$T/out" || true)" 0
echo hello >"$T/hello"
for _ in $(seq 1 45); do [ "$(signed $E /landing/a PUT "$T/hello")" = 200 ] && break; sleep 2; done

check "the estate's credentials write, read, list and delete in the landing bucket" \
	"$(signed $E /landing/b PUT "$T/hello") $(signed $E /landing/b GET) $(signed $E '/landing?list-type=2' GET) $(signed $E /landing/b DELETE)" "200 200 200 204"
check "and nothing in another, nor make one" \
	"$(signed $E /elsewhere/b PUT "$T/hello") $(signed $E '/elsewhere?list-type=2' GET) $(signed $E /mine PUT)" "403 403 403"
check "S3 refuses whoever has none: list, read, write, delete" \
	"$(code "https://$THIS_BIND_IP:9000/landing?list-type=2") $(code "https://$THIS_BIND_IP:9000/landing/a") $(code -T "$T/hello" "https://$THIS_BIND_IP:9000/landing/c") $(code -X DELETE "https://$THIS_BIND_IP:9000/landing/a")" "403 403 403 403"
check "S3's metrics answer, for Prometheus" "$(code "http://$THIS_BIND_IP:9327/metrics")" 200
# Every port the store listens on, whatever this release opens.
open=""
for p in $(ss -ltnpH | grep '"weed' | awk '{ print $4 }' | sed 's/.*://' | sort -un); do
	if other python3 -c "import socket; socket.create_connection(('$THIS_BIND_IP', $p), 3)" 2>/dev/null; then open="$open $p"; fi
done
check "only S3, its gRPC port and the metrics are reached from another host" "${open# }" "9000 9327 19000"
check "the filer does not list the bucket" "$(code "http://$THIS_BIND_IP:8888/buckets/landing/")" 000
check "nor write into it" "$(code -F "file=@$T/hello" "http://$THIS_BIND_IP:8888/buckets/landing/intruder")" 000
# messaging_pb.SeaweedS3IamCache/PutIdentity {intruder, INTRUDER/intruder-secret, all rights}
python3 - >"$T/identity" <<'PY'
import sys
f = lambda n, b: bytes([n << 3 | 2, len(b)]) + b
m = f(1, f(1, b"intruder") + f(2, f(1, b"INTRUDER") + f(2, b"intruder-secret")) + b"".join(f(3, r) for r in (b"Admin", b"Read", b"Write", b"List")))
sys.stdout.buffer.write(b"\0" + len(m).to_bytes(4, "big") + m)
PY
at=$THIS_BIND_IP:19000/messaging_pb.SeaweedS3IamCache/PutIdentity
ask() { curl -s -m 5 --http2-prior-knowledge -H 'content-type: application/grpc' -H 'te: trailers' -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || true; }
check "S3's gRPC port does not answer another host" "$(other curl -s -m 5 --http2-prior-knowledge -H 'content-type: application/grpc' \
	-H 'te: trailers' -o /dev/null -w '%{http_code}' --data-binary "@$T/identity" "http://$at" 2>/dev/null || true)" 000
check "nor over TLS, with a certificate of the estate's kind" "$(other curl -sk -m 5 --cert "$T/conf/tls.crt" --key "$T/conf/tls.key" \
	-o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:19000/" 2>/dev/null || true)" 000
ask --data-binary "@$T/identity" "http://$at" >/dev/null; sleep 1
check "and a user of the target itself makes himself no S3 administrator" "$(signed INTRUDER:intruder-secret '/landing?list-type=2' GET)" 403
[ "$fails" = 0 ] || { grep -v '^I' "$T/out" | tail -5; exit 1; }
