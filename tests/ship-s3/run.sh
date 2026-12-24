#!/usr/bin/env bash
# artio-ship against a live S3 server: Versity S3 Gateway over TLS, both
# backends that speak S3 (native and rclone), each provider that uses it.
#
#   tests/ship-s3/run.sh     (KEEP=1 leaves the containers up)
#
# It covers the S3 protocol as one server speaks it. It does not cover AWS,
# GCS or Azure. Everything runs in containers named $P-*, removed on exit,
# with any image it pulled. client.sh is what runs, beside the rclone binary.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
P=${SHIP_PREFIX:-artio-ship-s3}
S3_IMAGE=${S3_IMAGE:-versity/versitygw:v1.11.0}
RCLONE_IMAGE=${RCLONE_IMAGE:-rclone/rclone:1.71.2}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/artio-ship.XXXXXX")
PULLED=()

pull() {
	if ! docker image inspect "$1" >/dev/null 2>&1; then
		docker pull -q "$1" >/dev/null
		PULLED+=("$1")
	fi
}

cleanup() {
	local rc=$?
	if [ "$rc" -ne 0 ]; then docker logs --tail 40 "$P-server" 2>&1 || true; fi
	if [ -z "${KEEP:-}" ]; then
		docker rm -f "$P-server" "$P-gcs" "$P-client" >/dev/null 2>&1 || true
		docker volume rm "$P-data" "$P-iam" >/dev/null 2>&1 || true
		docker network rm "$P-net" >/dev/null 2>&1 || true
		if [ ${#PULLED[@]} -gt 0 ]; then docker image rm "${PULLED[@]}" >/dev/null 2>&1 || true; fi
	fi
	rm -rf "$WORK"
	exit "$rc"
}
trap cleanup EXIT

pull "$S3_IMAGE"
pull "$RCLONE_IMAGE"
mkdir "$WORK/t"
cd "$WORK/t"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=artio-test-ca" \
	-keyout ca.key -out ca.pem 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=s3.test" -keyout s3.key -out s3.csr 2>/dev/null
printf 'subjectAltName=DNS:s3.test,DNS:bad.s3.test,DNS:storage.googleapis.com,DNS:*.storage.googleapis.com,DNS:s3.us-east-1.amazonaws.com,DNS:*.s3.us-east-1.amazonaws.com\n' >san.ext
openssl x509 -req -in s3.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 \
	-extfile san.ext -out s3.pem 2>/dev/null
openssl rand -hex 24 | tr -d '\n' >secret
chmod 0644 s3.key # read inside the container; a throwaway key
chmod 0600 secret
cp "$HERE/client.sh" .
arch=$(docker version -f '{{.Server.Arch}}')
export CGO_ENABLED=0 GOOS=linux GOARCH="$arch"
(cd "$ROOT/artio-ship" && go build -o "$WORK/t/artio-ship" ./cmd/artio-ship)
go build -o "$WORK/t/corrupt" "$HERE/corrupt.go"
(cd "$ROOT/artio-ship" && go build -o "$WORK/t/policy" "$HERE/policy.go")

# The server answers to the names AWS and GCS have, as well as its own, so the
# aws and gcs providers are run exactly as they are in production and reach it
# instead. The network is internal: nothing here can leave the machine. One
# gateway takes one domain for bucket.domain names, so there are two, over the
# same objects.
docker network create --internal "$P-net" >/dev/null
docker volume create "$P-data" >/dev/null
docker volume create "$P-iam" >/dev/null
gateway() { # <name> <bucket domain> <network aliases...>
	local name=$1 domain=$2 alias aliases=()
	shift 2
	for alias in "$@" "$domain" "landing.$domain"; do aliases+=(--network-alias "$alias"); done
	docker create --name "$name" --network "$P-net" "${aliases[@]}" -v "$P-data:/data" -v "$P-iam:/iam" \
		--entrypoint sh "$S3_IMAGE" -c "exec versitygw --access artio --secret \"\$(cat /t/secret)\" \
		 --port :443 --iam-dir /iam --cert /t/s3.pem --key /t/s3.key --virtual-domain $domain posix /data" >/dev/null
	docker cp "$WORK/t" "$name:/t" >/dev/null
	docker start "$name" >/dev/null
}
gateway "$P-server" s3.us-east-1.amazonaws.com s3.test
gateway "$P-gcs" storage.googleapis.com
docker create --name "$P-client" --network "$P-net" --network-alias bad.s3.test \
	--entrypoint sleep "$RCLONE_IMAGE" 3600 >/dev/null
docker cp "$WORK/t" "$P-client:/t" >/dev/null
docker start "$P-client" >/dev/null
server=$(docker run --rm "$S3_IMAGE" --version | sed -n 's/^Version *: *//p')
echo "artio-ship $(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null) against Versity S3 Gateway $server over TLS; $(docker run --rm "$RCLONE_IMAGE" version | sed -n 1p)"

docker exec "$P-client" sh /t/client.sh first

# A user who may only write: the bucket's policy allows s3:PutObject and
# nothing else.
docker exec "$P-server" sh -c 'SSL_CERT_FILE=/t/ca.pem versitygw admin --access artio --secret "$(cat /t/secret)" \
	--endpoint-url https://s3.test create-user --access writer --secret "$(cat /t/secret)" --role user' >/dev/null
docker exec "$P-client" sh /t/client.sh writeonly

# The checksums a manifest carries are for this: the store's copy changes, and
# nothing in the store says so.
for b in native rclone; do
	docker exec "$P-server" sh -c "printf INTACT >/tmp/x && dd if=/tmp/x of=/data/landing/s3compat-access_key-$b/small.csv conv=notrunc 2>/dev/null"
done
docker exec "$P-client" sh /t/client.sh atrest

docker stop -t 1 "$P-server" >/dev/null
docker exec "$P-client" sh /t/client.sh outage &
outage=$!
sleep 4
docker start "$P-server" >/dev/null
wait "$outage"
echo "== artio-ship over S3: passed"
