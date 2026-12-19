#!/usr/bin/env bash
# The Kafka source against the Kafka of Cloudera Base 7.3.1 SP3: Apache Kafka
# 3.4.1 on ZooKeeper 3.8.1, secured the way a CDP cluster is: TLS, and SASL
# SCRAM over it. Apache publishes no image for 3.4.1 (apache/kafka starts at
# 3.7), so the broker is Bitnami's build of the Apache release; ZooKeeper is
# the official Apache image.
#
# Three listeners on one broker, each run through the same broker tests
# (internal/kafkaread, -run Broker) and one artio-extract kafka run:
#
#   PLAINTEXT                 localhost:19092
#   SASL_SSL SCRAM-SHA-512    localhost:19093   (CA-verified, hostname checked)
#   SSL                       localhost:19094
#
#   tests/kafka-cdp/run.sh     (CDP_KEEP=1 leaves the containers up)
#
# The client side is a Java-style client.properties with a PEM truststore,
# read by artio-extract's -kafka-properties. Everything is named
# $KAFKA_PREFIX-* and removed on exit, with any image it pulled.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
P=${KAFKA_PREFIX:-artio-kafka-cdp}
KAFKA_IMAGE=${KAFKA_IMAGE:-bitnamilegacy/kafka:3.4.1}
ZK_IMAGE=${ZK_IMAGE:-zookeeper:3.8.1}
WORK=$(mktemp -d "${TMPDIR:-/tmp}/artio-kafka.XXXXXX")
PULLED=()

pull() {
	if ! docker image inspect "$1" >/dev/null 2>&1; then
		docker pull -q "$1" >/dev/null
		PULLED+=("$1")
	fi
}

cleanup() {
	local rc=$?
	if [ "$rc" -ne 0 ]; then
		docker logs --tail 60 "$P-kafka" 2>&1 || true
	fi
	if [ -z "${CDP_KEEP:-}" ]; then
		docker rm -f "$P-kafka" "$P-zk" >/dev/null 2>&1 || true
		docker network rm "$P-net" >/dev/null 2>&1 || true
		if [ ${#PULLED[@]} -gt 0 ]; then docker image rm "${PULLED[@]}" >/dev/null 2>&1 || true; fi
	fi
	rm -rf "$WORK"
	exit "$rc"
}
trap cleanup EXIT

echo "== a CA and a broker certificate"
cd "$WORK"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=artio-test-ca" \
	-keyout ca.key -out ca.pem 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" \
	-keyout kafka.keystore.key -out broker.csr 2>/dev/null
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' >san.ext
openssl x509 -req -in broker.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 \
	-extfile san.ext -out kafka.keystore.pem 2>/dev/null
cp ca.pem kafka.truststore.pem
# Read by the broker's own user inside the container; a throwaway test key.
chmod 644 kafka.keystore.key
password=$(openssl rand -hex 16)

echo "== ZooKeeper ($ZK_IMAGE) and Kafka ($KAFKA_IMAGE)"
pull "$ZK_IMAGE"
pull "$KAFKA_IMAGE"
docker network create "$P-net" >/dev/null
docker run -d --name "$P-zk" --network "$P-net" "$ZK_IMAGE" >/dev/null
docker create --name "$P-kafka" --network "$P-net" \
	-p 19092:19092 -p 19093:19093 -p 19094:19094 \
	-e KAFKA_ENABLE_KRAFT=no \
	-e KAFKA_CFG_ZOOKEEPER_CONNECT="$P-zk:2181" \
	-e KAFKA_CFG_BROKER_ID=1 \
	-e ALLOW_PLAINTEXT_LISTENER=yes \
	-e KAFKA_CFG_LISTENERS=INTERNAL://:9092,PLAIN://:19092,CLIENT://:19093,TLS://:19094 \
	-e KAFKA_CFG_ADVERTISED_LISTENERS=INTERNAL://$P-kafka:9092,PLAIN://localhost:19092,CLIENT://localhost:19093,TLS://localhost:19094 \
	-e KAFKA_CFG_LISTENER_SECURITY_PROTOCOL_MAP=INTERNAL:PLAINTEXT,PLAIN:PLAINTEXT,CLIENT:SASL_SSL,TLS:SSL \
	-e KAFKA_CFG_INTER_BROKER_LISTENER_NAME=INTERNAL \
	-e KAFKA_CFG_SASL_ENABLED_MECHANISMS=SCRAM-SHA-512 \
	-e KAFKA_CLIENT_LISTENER_NAME=CLIENT \
	-e KAFKA_CLIENT_USERS=artio \
	-e KAFKA_CLIENT_PASSWORDS="$password" \
	-e KAFKA_TLS_TYPE=PEM \
	-e KAFKA_TLS_CLIENT_AUTH=none \
	-e KAFKA_CFG_SSL_CLIENT_AUTH=none \
	-e KAFKA_CFG_AUTO_CREATE_TOPICS_ENABLE=false \
	"$KAFKA_IMAGE" >/dev/null
mkdir -p "$WORK/certs"
cp "$WORK/kafka.keystore.pem" "$WORK/kafka.keystore.key" "$WORK/kafka.truststore.pem" "$WORK/certs/"
docker cp "$WORK/certs" "$P-kafka:/opt/bitnami/kafka/config/certs" >/dev/null
docker start "$P-kafka" >/dev/null

start=$SECONDS
until docker logs "$P-kafka" 2>&1 | grep 'started (kafka.server.KafkaServer)' >/dev/null; do
	if [ $((SECONDS - start)) -ge 180 ]; then echo "broker did not start" >&2; exit 1; fi
	sleep 2
done
docker exec "$P-kafka" kafka-topics.sh --version 2>/dev/null | sed -n 1p | sed 's/^/broker: Kafka /'

cat >"$WORK/scram.properties" <<EOF
security.protocol=SASL_SSL
sasl.mechanism=SCRAM-SHA-512
sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required \\
    username="artio" password="$password";
ssl.truststore.type=PEM
ssl.truststore.location=$WORK/kafka.truststore.pem
EOF
cat >"$WORK/tls.properties" <<EOF
security.protocol=SSL
ssl.truststore.type=PEM
ssl.truststore.location=$WORK/kafka.truststore.pem
EOF
: >"$WORK/plain.properties"

# A topic for the command a run executes, produced inside the broker.
docker exec "$P-kafka" kafka-topics.sh --bootstrap-server localhost:9092 --create \
	--topic cdp-events --partitions 2 --replication-factor 1 >/dev/null
printf '{"id":"1","pan":"4111111111111111","name":"Ada"}\n{"id":"2","pan":"5500000000000004","name":"Zo\xc3\xab"}\n{"id":"3","name":"Eve"}\n' |
	docker exec -i "$P-kafka" kafka-console-producer.sh --bootstrap-server localhost:9092 --topic cdp-events

cd "$ROOT/artio-extract"
go build -o "$WORK/artio-extract" ./cmd/artio-extract
for case in plain:19092 scram:19093 tls:19094; do
	name=${case%%:*} port=${case##*:}
	echo "== $name on localhost:$port"
	ARTIO_KAFKA_TEST_BROKERS=localhost:$port ARTIO_KAFKA_TEST_PROPERTIES="$WORK/$name.properties" \
		go test ./internal/kafkaread/ -run Broker -count=1 -v -timeout=300s |
		grep -E '^(--- |ok|FAIL)|connecting with' | sort -u
	ARTIO_KAFKA_PROPERTIES_FILE="$WORK/$name.properties" "$WORK/artio-extract" kafka \
		-brokers "localhost:$port" -topic cdp-events -columns id,pan,name \
		-out "$WORK/$name/out.parquet" | sed -n 1p | tee "$WORK/$name.out"
	grep -q 'cdp-events 3 messages' "$WORK/$name.out"
done

# A wrong password must be refused, not read as an empty topic.
sed "s/password=\"$password\"/password=\"wrong\"/" "$WORK/scram.properties" >"$WORK/bad.properties"
if "$WORK/artio-extract" kafka -kafka-properties "$WORK/bad.properties" -brokers localhost:19093 \
	-topic none -columns id -out "$WORK/bad/out.parquet" 2>"$WORK/bad.err"; then
	echo "a wrong SCRAM password was accepted" >&2
	exit 1
fi
echo "== wrong password refused: $(head -c 200 "$WORK/bad.err")"
echo "== Kafka 3.4.1 (PLAINTEXT, SSL, SASL_SSL SCRAM-SHA-512): passed"
