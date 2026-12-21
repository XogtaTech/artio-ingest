#!/usr/bin/env bash
# Kerberos at the Cloudera floor (Cloudera Base 7.3.1 SP3): the ingest path against a
# kerberised cluster shaped like a CDP one, every protection at privacy.
#
#   cluster  Hadoop 3.1.4 KDC, KMS and HDFS (the floor's Hadoop 3.1; HADOOP_VERSION
#            builds it on another, 3.4.2 for Cloudera 7.3.5): nameservice1, two NameNodes in HA
#            (nn1 standby, nn2 active), one DataNode; hadoop.rpc.protection
#            and dfs.data.transfer.protection privacy; /warehouse an
#            encryption zone. Hive 3.1.3's metastore over SASL at privacy.
#            All on Java 17 (cluster/, after artio-dr's secure fixture).
#   kafka    Apache Kafka 3.4.1 on ZooKeeper 3.8.1, a SASL_SSL GSSAPI listener.
#   spark    Spark 3.5.4 with Iceberg 1.5.2 on Java 17, logged in from a keytab.
#
# What it proves, with the client configuration a CDP administrator hands
# out (core-site.xml, hdfs-site.xml, hive-site.xml, krb5.conf, a keytab, a
# Kafka client.properties):
#
#   1. artio-load commits Iceberg tables into the metastore, on HDFS, in the
#      encryption zone: ../cdp-compat/write.sh's appends, snapshot replaces,
#      copy-on-write upsert and copybook unload, unchanged.
#   2. Every file it wrote is encrypted under the zone's key on disk.
#   3. Spark reads every table back and answers ../cdp-compat/read.sql with
#      ../cdp-compat/expected.tsv, value by value, as the unkerberised job does.
#   4. artio-extract kafka reads a topic over SASL_SSL GSSAPI.
#   5. A keytab whose key is not the principal's, and a principal the KDC does
#      not know, are refused by artio-load and artio-extract with a message
#      that says so.
#
# KRB_EXTRA_STEP=<script> is sourced after these, against the same cluster
# and tables: artio-etl's CI runs its own read-and-write step that way (it
# checks out this repository at a pinned commit). Without it, that step is
# said not to run here.
#
#   tests/kerberos-cdp/run.sh     (KRB_KEEP=1 leaves the containers up;
#                                  CDP_M2_DIR=<dir> keeps the cluster build's
#                                  Maven repository there between runs)
#
# Everything it starts is named $KRB_PREFIX-* and labelled artio.test=$KRB_PREFIX,
# and removed on exit with the images it built or pulled. Nothing is
# bind-mounted: files go in and out with docker cp.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
P=${KRB_PREFIX:-artio-krb}
LABEL="artio.test=$P"
SPARK_IMAGE=${SPARK_IMAGE:-apache/spark:3.5.4-java17}
HADOOP_VERSION=${HADOOP_VERSION:-3.1.4}
KAFKA_IMAGE=${KAFKA_IMAGE:-bitnamilegacy/kafka:3.4.1}
ZK_IMAGE=${ZK_IMAGE:-zookeeper:3.8.1}
ICEBERG=1.5.2
MAVEN=https://repo1.maven.org/maven2/org/apache/iceberg
WORK=$(mktemp -d "${TMPDIR:-/tmp}/artio-krb.XXXXXX")
JARS=${CDP_JAR_DIR:-$WORK/jars}
QOP=${ARTIO_QOP:-privacy}
PULLED=()
BUILT=("$P-cluster:test")

log() { printf '\n== %s\n' "$*"; }

pull() {
	if ! docker image inspect "$1" >/dev/null 2>&1; then
		docker pull -q "$1" >/dev/null
		PULLED+=("$1")
	fi
}

cleanup() {
	local rc=$?
	if [ "$rc" -ne 0 ]; then
		for c in cluster kafka spark; do
			docker ps -a --format '{{.Names}}' | grep -x "$P-$c" >/dev/null || continue
			echo "--- last lines of $P-$c"
			docker logs --tail 60 "$P-$c" 2>&1 | grep -v -E '^SLF4J|^\s+at |^NOTE: Picked' || true
		done
	fi
	if [ -z "${KRB_KEEP:-}" ]; then
		docker ps -aq --filter "label=$LABEL" | xargs -r docker rm -f >/dev/null 2>&1 || true
		docker image rm "${BUILT[@]}" >/dev/null 2>&1 || true
		if [ ${#PULLED[@]} -gt 0 ]; then docker image rm "${PULLED[@]}" >/dev/null 2>&1 || true; fi
	fi
	rm -rf "$WORK"
	exit "$rc"
}
trap cleanup EXIT

wait_for() { # wait_for <what> <seconds> <command...>
	local what=$1 limit=$2 start=$SECONDS
	shift 2
	until "$@" >/dev/null 2>&1; do
		if [ $((SECONDS - start)) -ge "$limit" ]; then
			echo "timed out after ${limit}s waiting for $what" >&2
			return 1
		fi
		sleep 3
	done
}

in_spark() { docker exec "$P-spark" "$@"; }

# Spark as a Cloudera user runs it: the client configuration directory, the
# realm's krb5.conf, and a keytab login (spark-submit --principal --keytab).
spark_sql() {
	docker exec -e HADOOP_CONF_DIR=/conf/hadoop -e SPARK_SUBMIT_OPTS=-Djava.security.krb5.conf=/conf/krb5.conf \
		"$P-spark" /opt/spark/bin/spark-sql -S \
		--principal "artio@$REALM" --keytab /conf/keytabs/artio.keytab \
		--conf spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions \
		--conf spark.sql.catalog.spark_catalog=org.apache.iceberg.spark.SparkSessionCatalog \
		--conf spark.sql.catalog.spark_catalog.type=hive \
		--conf spark.ui.enabled=false "$@"
}

answers() { grep -E '^(accounts|daily|daily_1219|ints|mf_types|mf_groups)[[:space:]]' | tr -d '\r' | sed 's/[[:space:]]*$//'; }

# expect_refusal <what> <want> <command...>: the command must fail, saying want.
expect_refusal() {
	local what=$1 want=$2
	shift 2
	if "$@" >"$WORK/refusal.out" 2>&1; then
		echo "$what was accepted" >&2
		return 1
	fi
	if ! grep -q "$want" "$WORK/refusal.out"; then
		echo "$what was refused, but not saying \"$want\":" >&2
		tail -5 "$WORK/refusal.out" >&2
		return 1
	fi
	echo "refused: $what: $(grep -m1 -o 'KERBEROS_LOGIN: .*' "$WORK/refusal.out" | cut -c1-240)"
}

arch=$(docker version -f '{{.Server.Arch}}')
log "build artio-extract and artio-load for linux/$arch"
mkdir -p "$WORK/stage/bin" "$WORK/stage/fixtures" "$JARS"
for m in artio-extract artio-load; do
	(cd "$ROOT/$m" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "$WORK/stage/bin/$m" "./cmd/$m")
done
python3 "$ROOT/tests/cdp-compat/seed.py" "$WORK/stage/fixtures/src.db"
cp "$ROOT"/artio-decode/testdata/types.{cpy,dat} "$ROOT"/tests/cdp-compat/groups.cpy "$ROOT"/tests/cdp-compat/groups-{1,2}.dat "$WORK/stage/fixtures/"
cp "$ROOT/tests/cdp-compat/write.sh" "$ROOT/tests/cdp-compat/read.sql" "$WORK/stage/"

log "fetch Iceberg $ICEBERG's Spark runtime"
a=iceberg-spark-runtime-3.5_2.12
[ -s "$JARS/$a-$ICEBERG.jar" ] ||
	curl -fsSL --retry 6 --retry-all-errors --retry-delay 10 -o "$JARS/$a-$ICEBERG.jar" "$MAVEN/$a/$ICEBERG/$a-$ICEBERG.jar"

log "build the cluster (Hadoop $HADOOP_VERSION, Hive 3.1.3, Java 17)"
for i in maven:3.9.9-eclipse-temurin-17 eclipse-temurin:17-jre-jammy "$SPARK_IMAGE" "$KAFKA_IMAGE" "$ZK_IMAGE"; do pull "$i"; done
# CDP_M2_DIR=<dir> carries Maven's local repository for the build between
# runs (CI restores and keeps it with actions/cache): it is loaded into the
# build's Maven cache first and the cache saved back after.
if [ -n "${CDP_M2_DIR:-}" ]; then "$ROOT/ci/m2-cache.sh" load "$CDP_M2_DIR"; fi
# The build's own output goes to a log, shown in full when the build fails:
# a Maven resolution error inside the image is otherwise invisible in CI.
if ! docker build --progress=plain --label "$LABEL" --build-arg HADOOP_VERSION="$HADOOP_VERSION" \
	-t "$P-cluster:test" -f "$HERE/cluster/Dockerfile" "$HERE" >"$WORK/cluster-build.log" 2>&1; then
	echo "cluster image build failed; Maven's errors and the build's last lines follow" >&2
	grep -aE '\[ERROR\]|maven attempt' "$WORK/cluster-build.log" | sed -n '1,60p' >&2 || true
	tail -n 40 "$WORK/cluster-build.log" >&2
	exit 1
fi
if [ -n "${CDP_M2_DIR:-}" ]; then "$ROOT/ci/m2-cache.sh" save "$CDP_M2_DIR"; fi

log "start the kerberised cluster (protection $QOP)"
docker run -d --name "$P-cluster" --label "$LABEL" -e ARTIO_QOP="$QOP" "$P-cluster:test" >/dev/null
wait_for "the cluster" 420 sh -c "docker logs $P-cluster 2>&1 | grep CLUSTER_READY >/dev/null"
docker logs "$P-cluster" 2>&1 | grep -E '^(KDC|HDFS|KMS):|\[hms\] HMS:'
# What a CDP administrator hands a client: the configuration directory, the
# realm's krb5.conf and keytabs. Test keys, for this run only.
docker cp "$P-cluster:/conf" "$WORK/conf" >/dev/null
REALM=$(tr -d '\n' <"$WORK/conf/realm")

log "start ZooKeeper ($ZK_IMAGE) and Kafka ($KAFKA_IMAGE) with a SASL_SSL GSSAPI listener"
mkdir -p "$WORK/kafka"
(
	cd "$WORK/kafka"
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=artio-test-ca" -keyout ca.key -out ca.pem 2>/dev/null
	openssl req -newkey rsa:2048 -nodes -subj "/CN=localhost" -keyout broker.key -out broker.csr 2>/dev/null
	printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' >san.ext
	openssl x509 -req -in broker.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile san.ext -out broker.pem 2>/dev/null
	openssl rand -hex 16 >store.pw
	openssl pkcs12 -export -in broker.pem -inkey broker.key -out broker.p12 -passout "file:store.pw"
)
cat >"$WORK/kafka/server.properties" <<EOF
broker.id=1
zookeeper.connect=localhost:2181
log.dirs=/tmp/kafka-logs
listeners=INTERNAL://127.0.0.1:19092,SASL_SSL://localhost:19093
advertised.listeners=INTERNAL://127.0.0.1:19092,SASL_SSL://localhost:19093
listener.security.protocol.map=INTERNAL:PLAINTEXT,SASL_SSL:SASL_SSL
inter.broker.listener.name=INTERNAL
sasl.enabled.mechanisms=GSSAPI
sasl.kerberos.service.name=kafka
listener.name.sasl_ssl.gssapi.sasl.jaas.config=com.sun.security.auth.module.Krb5LoginModule required \\
    useKeyTab=true storeKey=true keyTab="/conf/keytabs/kafka.keytab" principal="kafka/localhost@$REALM";
ssl.keystore.type=PKCS12
ssl.keystore.location=/conf/kafka/broker.p12
ssl.keystore.password=$(cat "$WORK/kafka/store.pw")
ssl.client.auth=none
offsets.topic.replication.factor=1
auto.create.topics.enable=false
EOF
docker run -d --name "$P-zk" --label "$LABEL" --network "container:$P-cluster" "$ZK_IMAGE" >/dev/null
docker create --name "$P-kafka" --label "$LABEL" --network "container:$P-cluster" -u 0 \
	-e KAFKA_OPTS="-Djava.security.krb5.conf=/conf/krb5.conf" \
	--entrypoint /opt/bitnami/kafka/bin/kafka-server-start.sh "$KAFKA_IMAGE" /conf/kafka/server.properties >/dev/null
cp -R "$WORK/conf" "$WORK/kconf"
cp "$WORK/kafka/server.properties" "$WORK/kafka/broker.p12" "$WORK/kconf/"
mkdir -p "$WORK/kconf/kafka" && mv "$WORK/kconf/server.properties" "$WORK/kconf/broker.p12" "$WORK/kconf/kafka/"
docker cp "$WORK/kconf" "$P-kafka:/conf" >/dev/null
docker start "$P-kafka" >/dev/null
wait_for "the broker" 240 sh -c "docker logs $P-kafka 2>&1 | grep 'started (kafka.server.KafkaServer)' >/dev/null"
kafka_version=$(docker exec "$P-kafka" /opt/bitnami/kafka/bin/kafka-topics.sh --version 2>/dev/null)
echo "broker: Kafka $(echo "$kafka_version" | sed -n 1p)"
docker exec "$P-kafka" /opt/bitnami/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:19092 --create \
	--topic cdp-events --partitions 2 --replication-factor 1 >/dev/null
printf '{"id":"1","pan":"4111111111111111","name":"Ada"}\n{"id":"2","pan":"5500000000000004","name":"Zo\xc3\xab"}\n{"id":"3","name":"Eve"}\n' |
	docker exec -i "$P-kafka" /opt/bitnami/kafka/bin/kafka-console-producer.sh --bootstrap-server 127.0.0.1:19092 --topic cdp-events

log "start Spark ($SPARK_IMAGE)"
# Hadoop's Kerberos code reads the JDK's default realm through
# sun.security.krb5, which Java 17 closes unless opened.
docker run -d --name "$P-spark" --label "$LABEL" --network "container:$P-cluster" -u 0 \
	-e JDK_JAVA_OPTIONS="--add-exports=java.security.jgss/sun.security.krb5=ALL-UNNAMED --add-opens=java.security.jgss/sun.security.krb5=ALL-UNNAMED" \
	--entrypoint sleep "$SPARK_IMAGE" infinity >/dev/null
in_spark mkdir -p /work
docker cp "$WORK/stage/." "$P-spark:/work/" >/dev/null
docker cp "$WORK/conf" "$P-spark:/conf" >/dev/null
docker cp "$WORK/kafka/ca.pem" "$P-spark:/conf/kafka-ca.pem" >/dev/null
docker cp "$JARS/$a-$ICEBERG.jar" "$P-spark:/opt/spark/jars/" >/dev/null
java_version=$(in_spark java -version 2>&1)
echo "spark: Java $(echo "$java_version" | grep version | sed -n 1p)"

# The catalog properties: the client configuration directory and the login.
# artio-run passes a catalogs-file entry's properties through as they are.
CATALOG_PROPS="hadoop.conf-dir=/conf/hadoop,kerberos.principal=artio@$REALM,kerberos.keytab=/conf/keytabs/artio.keytab,kerberos.krb5-conf=/conf/krb5.conf"

log "write: artio-extract + artio-load through the kerberised metastore, into HDFS nameservice1's encryption zone"
docker exec -e CDP_CATALOG_PROPS="$CATALOG_PROPS" "$P-spark" bash /work/write.sh \
	thrift://localhost:29083 hdfs://nameservice1/warehouse

log "check: every file under /warehouse/cdp.db is encrypted on disk"
docker exec "$P-cluster" java -Djava.security.krb5.conf=/conf/krb5.conf -cp '/cluster/classes:/cluster/lib/*' \
	com.xogtatech.artio.kerberos.SecureCdpCluster verify /conf/hadoop /cluster/services.keytab \
	"hdfs/localhost@$REALM" /warehouse/cdp.db landing-key 2>&1 | grep -E '^(ENCRYPTION_ZONE|NOT_ENCRYPTED|PLAINTEXT)'

spark_version=$(in_spark /opt/spark/bin/spark-submit --version 2>&1 || true)
log "read: Spark $(echo "$spark_version" | grep -o 'version [0-9.]*' | sed -n 1p) + Iceberg $ICEBERG, Kerberos as artio@$REALM"
spark_sql -f /work/read.sql 2>"$WORK/spark.err" | answers >"$WORK/spark.tsv" || { tail -40 "$WORK/spark.err"; exit 1; }
if diff -u "$ROOT/tests/cdp-compat/expected.tsv" "$WORK/spark.tsv"; then
	echo "spark: all $(wc -l <"$WORK/spark.tsv" | tr -d ' ') checks match tests/cdp-compat/expected.tsv"
else
	echo "spark: answers differ from tests/cdp-compat/expected.tsv" >&2
	exit 1
fi

log "kafka: artio-extract over SASL_SSL GSSAPI"
cat >"$WORK/gssapi.properties" <<EOF
security.protocol=SASL_SSL
sasl.mechanism=GSSAPI
sasl.kerberos.service.name=kafka
sasl.jaas.config=com.sun.security.auth.module.Krb5LoginModule required \\
    useKeyTab=true storeKey=true keyTab="/conf/keytabs/artio.keytab" principal="artio@$REALM";
ssl.truststore.type=PEM
ssl.truststore.location=/conf/kafka-ca.pem
EOF
sed 's#/conf/keytabs/artio.keytab#/conf/keytabs/wrong.keytab#' "$WORK/gssapi.properties" >"$WORK/wrong.properties"
sed -e 's#/conf/keytabs/artio.keytab#/conf/keytabs/ghost.keytab#' -e "s#artio@$REALM#ghost@$REALM#" "$WORK/gssapi.properties" >"$WORK/ghost.properties"
for f in gssapi wrong ghost; do docker cp "$WORK/$f.properties" "$P-spark:/work/$f.properties" >/dev/null; done
docker exec -e KRB5_CONFIG=/conf/krb5.conf -w /work "$P-spark" /work/bin/artio-extract kafka \
	-kafka-properties /work/gssapi.properties -brokers localhost:19093 -topic cdp-events \
	-columns id,pan,name -out /work/kafka/out.parquet >"$WORK/kafka.out"
head -1 "$WORK/kafka.out"
grep -q 'cdp-events 3 messages' "$WORK/kafka.out"

# The way artio-run reaches the catalog before a run (its preflight): the
# properties in PUSHPARQ_CATALOG_PROPS, as a catalogs-file entry carries them.
log "catalog: artio-load catalog, as artio-run's preflight asks it"
docker exec -e PUSHPARQ_CATALOG_PROPS="$CATALOG_PROPS" "$P-spark" /work/bin/artio-load catalog \
	-catalog-provider hive -catalog-uri thrift://localhost:29083 -table cdp.accounts >"$WORK/catalog.out"
head -c 300 "$WORK/catalog.out"
echo

log "refusals: a wrong keytab and an unknown principal"
krb_props() { echo "hadoop.conf-dir=/conf/hadoop,kerberos.principal=$1@$REALM,kerberos.keytab=/conf/keytabs/$2.keytab,kerberos.krb5-conf=/conf/krb5.conf"; }
expect_refusal "artio-load with a keytab that is not artio's" "is not the principal's current key" \
	docker exec -e PUSHPARQ_CATALOG_PROPS="$(krb_props artio wrong)" "$P-spark" /work/bin/artio-load catalog \
	-catalog-provider hive -catalog-uri thrift://localhost:29083 -table cdp.accounts
expect_refusal "artio-load as a principal the KDC does not know" "does not know the principal" \
	docker exec -e PUSHPARQ_CATALOG_PROPS="$(krb_props ghost ghost)" "$P-spark" /work/bin/artio-load catalog \
	-catalog-provider hive -catalog-uri thrift://localhost:29083 -table cdp.accounts
for f in wrong ghost; do
	want="is not the principal's current key"
	[ "$f" = ghost ] && want="does not know the principal"
	expect_refusal "artio-extract kafka with $f.keytab" "$want" \
		docker exec -e KRB5_CONFIG=/conf/krb5.conf -w /work "$P-spark" /work/bin/artio-extract kafka \
		-kafka-properties "/work/$f.properties" -brokers localhost:19093 -topic cdp-events -columns id -out /work/bad/out.parquet
done

if [ -n "${KRB_EXTRA_STEP:-}" ]; then
	log "extra step: $KRB_EXTRA_STEP"
	# shellcheck source=/dev/null
	. "$KRB_EXTRA_STEP"
else
	log "artio-etl's read-and-write step is not run here: artio-etl's CI runs this script with its own (KRB_EXTRA_STEP)"
fi

log "Kerberos at the Cloudera 7.3.1 SP3 floor (Hadoop $HADOOP_VERSION, protection $QOP, HA nameservice, encryption zone): passed"
