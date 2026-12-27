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
. "$HERE/cut.sh"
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

# shellcheck disable=SC2034 # read in the role's own lines
fence=/usr/local/lib/xogta/store-fence.sh
THIS_BIND_IP=10.99.1.1 STORE_USER=games SOMEBODY=daemon
DATA=$T/store MASTER_PORT=9333 VOLUME_PORT=8080 S3_PORT=9000 METRICS_PORT=9327 BUCKET=landing S3_ACCESS_KEY=ESTATE S3_SECRET_KEY=estate-secret
STORE_LOG=$T/found.log
export DATA MASTER_PORT VOLUME_PORT S3_PORT METRICS_PORT BUCKET S3_ACCESS_KEY S3_SECRET_KEY THIS_BIND_IP STORE_USER STORE_LOG
mkdir -p "$DATA/data" "$DATA/conf" "$DATA/logs"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=store -addext "subjectAltName=IP:$THIS_BIND_IP" \
	-keyout "$DATA/conf/tls.key" -out "$DATA/conf/tls.crt" 2>/dev/null
# shellcheck disable=SC1091 # beside this test, functions only
(. "$HERE/../lib.sh"; eval "$(sed -n '/^put_file "$DATA\/conf\/s3.json"/,/^EOF$/p' "$ROLE/setup.sh" | sed 's/ seaweed:seaweed / root:root /')"); [ -s "$DATA/conf/s3.json" ] || { echo "FAIL the role's lines for s3.json are gone"; exit 1; }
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
stop() { pkill -f "$T/store/data" || true; while pgrep -f "$T/store/data" >/dev/null; do sleep 1; done; }
# An identity as the store keeps it.
echo '{"name":"intruder","credentials":[{"access_key":"INTRUDER","secret_key":"intruder-secret","status":"Active"}],"actions":["Admin"]}' >"$T/x"; chmod 644 "$T/x"

# As 1.0.0.103 ran it, with small volumes: a second bucket needs some of its own.
runuser -u $STORE_USER -- "$WEED" -logdir="$DATA/logs" server -dir="$DATA/data" -ip=$THIS_BIND_IP -master.port=9333 -volume.max=200 -master.volumeSizeLimitMB=30 \
	-volume.port=8080 -s3 -s3.port=9000 -s3.config="$DATA/conf/s3-old.json" -s3.cert.file="$DATA/conf/tls.crt" \
	-s3.key.file="$DATA/conf/tls.key" -metricsPort=9327 >"$T/out" 2>&1 &
for _ in $(seq 1 30); do weed_shell $THIS_BIND_IP "s3.bucket.create -name landing" >/dev/null || true; weed_shell $THIS_BIND_IP s3.bucket.list | grep -q landing && break; sleep 2; done
writes
echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":["s3:*"],"Resource":["arn:aws:s3:::landing","arn:aws:s3:::landing/*"]}]}' >"$T/policy"
echo '<LifecycleConfiguration><Rule><ID>x</ID><Filter><Prefix></Prefix></Filter><Status>Enabled</Status><Expiration><Days>1</Days></Expiration></Rule></LifecycleConfiguration>' >"$T/lifecycle"
chmod 644 "$T/policy" "$T/lifecycle"
cp "$T/x" "$T/intruder.json"
put() { other curl -s -g -F "file=@$1;filename=x" "http://$THIS_BIND_IP:8888$2" -o /dev/null; }
other curl -s -F "file=@$T/intruder.json" "http://$THIS_BIND_IP:8888/etc/iam/identities/intruder.json" -o /dev/null
weed_shell $THIS_BIND_IP "fs.mkdir /etc/iam/groups" >/dev/null
# Names that a list of lines, or a command line, cannot carry; more files than
# one page of the filer's list; beside the key that has to stay, one like it.
sed 's/INTRUDER/HIDDEN/; s/intruder"/hidden"/' "$T/x" >"$T/hidden"; chmod 644 "$T/hidden"
put "$T/hidden" /etc/iam/identities/%0Ahidden.json; put "$T/x" "/etc/a%20folder/of%20his"
other python3 -c '
import http.client, sys
c = http.client.HTTPConnection(sys.argv[1], 8888)
for i in range(1200):
    c.request("PUT", "/etc/many/%04d" % i, body=b"x"); c.getresponse().read()' $THIS_BIND_IP
printf '%064d' 7 >"$T/kek"; chmod 644 "$T/kek"; put "$T/kek" /etc/s3/sse_kek; put "$T/kek" /etc/s3/sse_kek_his
# And one in folders that look like the ones store-close.sh makes.
put "$T/kek" /set-aside-zz/s3/sse_kek; put "$T/kek" /set-aside-20200101T000000Z/s3/sse_kek
# A bucket that had ownership controls once, and an object anybody may read.
echo '<OwnershipControls xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Rule><ObjectOwnership>ObjectWriter</ObjectOwnership></Rule></OwnershipControls>' >"$T/own"; chmod 644 "$T/own"
as ESTATE:estate-secret PUT '/landing?ownershipControls' "$T/own" >/dev/null; as ESTATE:estate-secret DELETE '/landing?ownershipControls' >/dev/null
other curl -sk -o /dev/null --aws-sigv4 aws:amz:us-east-1:s3 --user "$S3_ACCESS_KEY:$S3_SECRET_KEY" -H 'x-amz-acl: public-read' -T "$T/x" "https://$THIS_BIND_IP:9000/landing/public"
# An old version anybody may read, and a policy for a single object.
echo '<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Status>Enabled</Status></VersioningConfiguration>' >"$T/versioning"
echo '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":["s3:GetObject"],"Resource":["arn:aws:s3:::versions/one"]}]}' >"$T/policy-one"
chmod 644 "$T/versioning" "$T/policy-one"
as ESTATE:estate-secret PUT /versions >/dev/null; as ESTATE:estate-secret PUT '/versions?versioning' "$T/versioning" >/dev/null
version=$(other curl -sk -o /dev/null -D - --aws-sigv4 aws:amz:us-east-1:s3 --user "$S3_ACCESS_KEY:$S3_SECRET_KEY" -H 'x-amz-acl: public-read' -T "$T/x" "https://$THIS_BIND_IP:9000/versions/old" |
	tr -d '\r' | sed -n 's/^[Xx]-[Aa]mz-[Vv]ersion-[Ii]d: //p')
as ESTATE:estate-secret PUT /versions/old "$T/x" >/dev/null; as ESTATE:estate-secret PUT /versions/one "$T/x" >/dev/null
as ESTATE:estate-secret PUT '/versions?policy' "$T/policy-one" >/dev/null
anybody() { other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000$1"; }
as ESTATE:estate-secret PUT '/landing?policy' "$T/policy" >/dev/null; as ESTATE:estate-secret PUT '/landing?lifecycle' "$T/lifecycle" >/dev/null
key_before=$(other curl -s "http://$THIS_BIND_IP:8888/etc/iam/sts_signing_key" | sha256sum)
sleep 3
[ "$(as INTRUDER:intruder-secret GET '/landing?list-type=2') $(as HIDDEN:intruder-secret GET '/landing?list-type=2') $(other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing?list-type=2")" = "200 200 200" ] ||
	{ echo "FAIL nothing was planted, so nothing is tested"; exit 1; }
[ -n "$version" ] && [ "$(anybody "/versions/old?versionId=$version") $(anybody /versions/old) $(anybody /versions/one)" = "200 403 200" ] ||
	{ echo "FAIL no old version, or no policy for one object, was planted: '$version' $(anybody "/versions/old?versionId=$version") $(anybody /versions/old) $(anybody /versions/one)"; exit 1; }
stop

# The role's steps, those it has.
# shellcheck disable=SC1091 # beside this test, functions only
. "$HERE/../lib.sh"
if command -v store_internal_tls >/dev/null 2>&1; then store_internal_tls "$DATA/conf/internal" $STORE_USER; fi
if command -v store_fence >/dev/null 2>&1; then store_fence $STORE_USER "$T/store.nft" 10.99.1.9; fi
if [ -r "$ROLE/store-close.sh" ]; then
	mkdir -p "$T/role"; cp "$ROLE/store-close.sh" "$HERE/../lib.sh" "$T/role/"
	# A store that answers S3 and its first question, and not the next ones:
	# nothing is known then, and it must not start.
	cat >"$T/weed-mute" <<'EOF'
#!/usr/bin/env python3
import http.server, json, os, ssl, sys, threading
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path, how = self.path.split("?")[0], os.environ["MUTE"]
        e = lambda n, d: {"FullPath": n, "Mode": d << 31, "Extended": None, "Content": None}
        page = {"Path": "", "Entries": [e("/etc", 1)], "ShouldDisplayLoadMore": False}
        code = 200
        if path not in ("/", ""):
            page = {"Path": "/etc", "Entries": [], "ShouldDisplayLoadMore": how == "more"}
            code = 500 if how == "error" else 200
        body = b"<html>" if how == "html" and code == 200 and path not in ("/", "") else json.dumps(page).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        self.send_response(204); self.end_headers()
    do_PUT = do_DELETE = do_POST
    def log_message(self, *a): pass
if sys.argv[1] == "shell": sys.exit(1)
s = http.server.ThreadingHTTPServer(("127.0.0.1", int(os.environ["S3_PORT"])), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(os.environ["DATA"] + "/conf/tls.crt", os.environ["DATA"] + "/conf/tls.key")
s.socket = c.wrap_socket(s.socket, server_side=True)
threading.Thread(target=s.serve_forever, daemon=True).start()
http.server.ThreadingHTTPServer(("127.0.0.1", 8888), H).serve_forever()
EOF
	chmod 755 "$T/weed-mute"; closed=""
	for how in error html more; do
		if MUTE=$how WEED="$T/weed-mute" timeout 60 sh "$T/role/store-close.sh" close >"$T/mute" 2>&1; then closed="$closed $how"
		elif ! grep -q 'did not say what is in it' "$T/mute"; then closed="$closed $how:$(tail -1 "$T/mute")"; fi
	done
	check "a store that does not say what is in it is not taken for a clean one" "$closed" ""
	# A shell of the store that fails, which finds nothing if nobody asks how it ended.
	cat >"$T/weed-2" <<EOF
#!/bin/sh
[ "\$1" = shell ] || exec $WEED "\$@"
said=\$(cat); case \$said in fs.tree* ) exit 1 ;; esac
printf '%s\n' "\$said" | exec $WEED "\$@"
EOF
	chmod 755 "$T/weed-2"
	WEED="$T/weed-2" sh "$T/role/store-close.sh" close >"$T/said" 2>&1 || { cat "$T/said"; echo "FAIL store-close.sh"; fails=$((fails + 1)); }
	while pgrep -f "$T/store/data" >/dev/null; do sleep 1; done
fi
start() {
	run=$(sed -n '/^ExecStart=\/usr\/local\/bin\/weed/,/[^\\]$/p' "$ROLE/setup.sh" | sed 's/^ExecStart=\/usr\/local\/bin\/weed//; s/\\$//' | tr '\n' ' ')
	eval "runuser -u $STORE_USER -- \"$WEED\" $run" >"$T/out" 2>&1 &
	writes
}
start
at=127.0.0.1; ss -ltnH | grep -q "127.0.0.1:9333" || at=$THIS_BIND_IP

check "the planted administrator is one no more" "$(as INTRUDER:intruder-secret GET '/landing?list-type=2')" 403
check "nor is one whose file name begins with a new line" "$(as HIDDEN:intruder-secret GET '/landing?list-type=2')" 403
check "an object made public is so no more" "$(other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing/public")" 403
check "nor is an old version made public, nor what a policy for one object opened" "$(anybody "/versions/old?versionId=$version") $(anybody /versions/one)" "403 403"
check "the planted policy lets nobody in" "$(other curl -sk -o /dev/null -w '%{http_code}' "https://$THIS_BIND_IP:9000/landing?list-type=2")" 403
check "the estate's own credentials work" "$(as ESTATE:estate-secret GET /landing/w)" 200
check "nothing is left on the bucket, the lifecycle that would empty it included" \
	"$(weed_shell $at 'fs.meta.cat /buckets/landing' >"$T/meta"; grep -c '"name": *"landing"' "$T/meta" || true) $(grep -c 's3-bucket' "$T/meta" || true)" "1 0"
check "the signing key is another" "$([ "$(curl -s "http://$at:8888/etc/iam/sts_signing_key" | sha256sum)" = "$key_before" ] && echo same || echo another)" another
check "what was found is named" "$(grep -c 'set aside .*/identities/intruder.json\|set aside the policy of the bucket landing\|set aside the lifecycle of the bucket landing' "$T/said" 2>/dev/null || true)" 3
check "an empty folder is not" "$(grep -c 'set aside .*/groups' "$T/said" 2>/dev/null || true)" 0
check "of what is too much to print, every name is in a file" "$(cat "$DATA"/conf/set-aside/*/files 2>/dev/null | grep -c '^/many/' || true)" 1200
check "the key that encrypts objects at rest stays, and nothing else" "$(curl -s "http://$at:8888/etc/s3/sse_kek" | cmp - "$T/kek" && weed_shell $at "fs.ls /etc/s3" | paste -sd' ' -) $(code "http://$at:8888/etc/s3/sse_kek_his")" "sse_kek 404"
check "and logged, with no secret" "$(grep -c 'set aside the' "$T/found.log" 2>/dev/null || true) $(cat "$T/said" "$T/found.log" 2>/dev/null | grep -c intruder-secret || true)" "3 0"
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
check "and the store does not start without the fence" "$(sed -n '/^install_unit xogta-seaweedfs.service/,/^EOF$/p' "$ROLE/setup.sh" | grep -cF 'ExecStartPre=+$fence')" 1

# Somebody takes the rules away: all of them, the chain's, or the table.
guard() { STORE_NFT="$T/store.nft" STORE_CLOSED="$T/store.closed" STORE_RUN="$T/run" sh "$ROLE/store-fence.sh" >/dev/null 2>&1 || echo "FAILED "; }
reaches() { somebody python3 -c "import socket; socket.create_connection(('127.0.0.1', $1), 2)" 2>/dev/null && echo open || echo closed; }
marks() { for m in closed opened; do [ ! -e "$T/store.$m" ] || printf ' %s' $m; done; }
rm -rf "$T/run"; nft flush ruleset; : >"$T/store.closed"
check "after a restart of the host the rules are loaded, and it is no finding" "$(guard)$(reaches 8888)$(marks)" "closed closed"
check "nor is a check that finds them there" "$(guard)$(reaches 8888)$(marks)" "closed closed"
for gone in "flush ruleset" "flush table inet artio_store" "flush chain inet artio_store local" "add table inet artio_store { flags dormant; }"; do
	: >"$T/store.closed"; rm -f "$T/store.opened"
	eval "nft '$gone'" 2>/dev/null; was=$(reaches 8888)
	check "after nft $gone they are loaded again, and the next install looks again" "$was $(guard)$(reaches 8888)$(marks)" "open closed opened"
done
if id prometheus >/dev/null 2>&1; then had=yes; else had=no; useradd --system prometheus; fi
store_fence $STORE_USER "$T/store.nft" $THIS_BIND_IP prometheus
check "where the target is the orchestra host too, Prometheus reads the metrics and nobody else" \
	"$(runuser -u prometheus -- curl -s -o /dev/null -w '%{http_code}' -m 3 "http://$THIS_BIND_IP:9327/metrics" 2>/dev/null) $(runuser -u prometheus -- curl -s -o /dev/null -w '%{http_code}' -m 3 http://127.0.0.1:8888/ 2>/dev/null) $(reaches 9327)" "200 000 closed"
[ "$had" = yes ] || userdel prometheus

# A key for objects at rest in a folder that looks like the script's own, and the
# store has none. Then one that a run which was cut off had really moved.
store_fence $STORE_USER "$T/store.nft" 10.99.1.9
again() { stop; sh "$T/role/store-close.sh" close >"$T/said" 2>&1 || cat "$T/said"; start; }
kek() { curl -s -o "$T/got" -w '%{http_code}' "http://$at:8888/etc/s3/sse_kek"; [ ! -e "$T/got" ] || ! cmp -s "$T/got" "$T/kek" || echo " the key"; }
printf '%s\n' "2020-01-01T00:00:00Z moving /etc of the store aside, as /set-aside-20200101T000000Z" "2020-01-01T00:00:01Z moved /etc of the store aside" >>"$T/found.log"
curl -s -X DELETE "http://$at:8888/etc/s3?recursive=true"; again
check "a key in a folder that no run left behind is not taken" "$(kek) $(grep -c 'not taken as the key' "$T/said" || true)" "404 2"
curl -s -X POST "http://$at:8888/set-aside-20210101T000000Z?mv.from=/set-aside-zz"
echo "2021-01-01T00:00:00Z moving /etc of the store aside, as /set-aside-20210101T000000Z" >>"$T/found.log"; again
check "the one of a run that was cut off is" "$(kek)" "200 the key"

# The step of the role itself: until what is in the store is settled, no unit of
# it can start, a restart of the host included.
mkdir -p "$T/etc/systemd/system" "$T/etc/xogta" "$T/here" "$T/d/data/filerldb2"
: >"$T/d/data/filerldb2/1.ldb"; chmod 755 "$T/d/data/filerldb2"; chmod 644 "$T/d/data/filerldb2/1.ldb"
cut_out "$ROLE/setup.sh" '^# Closed is: ' '^install_unit xogta-seaweedfs.service' | sed '$d' | sed "s|/etc/|$T/etc/|g; s|/usr/local/lib/xogta|$T/lib|g" >"$T/step"
cp "$ROLE/store-fence.sh" "$T/here/"
step_runs() { # step_runs <what store-close.sh exits with>
	echo "ExecStart=/usr/local/bin/weed" >"$T/etc/systemd/system/xogta-seaweedfs.service"
	echo "exit $1" >"$T/here/store-close.sh"
	(
		set -eu
		systemctl() { :; }; pkg_install() { :; }; store_fence() { :; }; step() { :; }; fail() { exit 1; }
		# shellcheck disable=SC2034 # the step's own
		DATA=$T/d here=$T/here
		. "$T/step"
	) >/dev/null 2>&1 || true
	readlink "$T/etc/systemd/system/xogta-seaweedfs.service" || ls "$T/etc/systemd/system"
}
check "a store that could not be settled stays stopped after a restart of the host" "$(step_runs 1)" /dev/null
check "and a settled one is free to start" "$(step_runs 0)" ""
check "the store's files are its own, those it makes later too" \
	"$(stat -c %a "$T/d/data/filerldb2" "$T/d/data/filerldb2/1.ldb" | paste -sd' ' -) $(sed -n '/^install_unit xogta-seaweedfs.service/,/^EOF$/p' "$ROLE/setup.sh" | grep -c '^UMask=0077$')" "700 600 1"
[ "$fails" = 0 ] || exit 1
