#!/usr/bin/env bash
# Cloudera Base on premises compatibility: what Artio lands in the lake, read
# by the engines the platform floor (7.3.1 SP3, 7.3.1.500) ships, at their
# Cloudera versions. Cloudera's own binaries are not public, so the Apache
# releases of the same versions stand in:
#
#   Hive Metastore + HiveServer2   apache/hive:3.1.3 (Cloudera: Hive 3.1.3000)
#   Spark 3.5.4 + Iceberg 1.5.2    apache/spark:3.5.4-scala2.12-java17-ubuntu
#                                  + iceberg-spark-runtime-3.5_2.12-1.5.2
#   Hive's Iceberg storage handler iceberg-hive-runtime-1.5.2 + iceberg-hive3-1.5.2
#   Impala 4.4                     apache/impala:4.4.1-* (CDP_IMPALA=1)
#
# 7.3.5.0 is the same run with CDP_SPARK_IMAGE (3.5.8), CDP_ICEBERG_VERSION
# (1.10.1) and CDP_IMPALA_TAG (4.5.0). Iceberg stopped publishing a Hive
# runtime after 1.6, so Hive always reads through CDP_HIVE_ICEBERG_VERSION's
# (1.5.2); CDP_HIVE=0 leaves Hive out where a run would only repeat it.
#
# artio-extract and artio-load (built from this checkout) write through the
# Hive Metastore catalog; each engine then answers read.sql, and its answers
# must equal expected.tsv (Hive: its rows must equal hive-expected.tsv; see
# hive-read.sql). Hive also reads the same data files as a plain
# Parquet table, which is Parquet 1.10 (Hive 3.1's parquet-hadoop-bundle)
# rather than the Parquet Iceberg shades.
#
#   tests/cdp-compat/run.sh            # write, then Spark and Hive
#   CDP_IMPALA=1 tests/cdp-compat/run.sh   # and Impala too
#   CDP_KEEP=1 ...                     # leave the containers up afterwards
#   CDP_JAR_DIR=<dir>                  # keep the Iceberg jars between runs
#
# Everything it creates is named $CDP_PREFIX-* (default artio-cdp) and removed
# on exit, images it pulled included unless CDP_KEEP_IMAGES=1. Nothing is
# bind-mounted: files go in with docker cp, so it runs where Docker cannot
# share the checkout's path (Docker Desktop and /tmp).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
P=${CDP_PREFIX:-artio-cdp}
HIVE_IMAGE=${CDP_HIVE_IMAGE:-apache/hive:3.1.3}
SPARK_IMAGE=${CDP_SPARK_IMAGE:-apache/spark:3.5.4-scala2.12-java17-ubuntu}
# shellcheck disable=SC2034 # read by impala.sh, which this script sources
IMPALA_TAG=${CDP_IMPALA_TAG:-4.4.1}
ICEBERG=${CDP_ICEBERG_VERSION:-1.5.2}
HIVE_ICEBERG=${CDP_HIVE_ICEBERG_VERSION:-1.5.2}
HIVE=${CDP_HIVE:-1}
MAVEN=https://repo1.maven.org/maven2/org/apache/iceberg
WORK=$(mktemp -d "${TMPDIR:-/tmp}/artio-cdp.XXXXXX")
PULLED=()

log() { printf '\n== %s\n' "$*"; }

pull() { # pull <image>: pull unless present, and remember what we pulled
	if ! docker image inspect "$1" >/dev/null 2>&1; then
		docker pull -q "$1" >/dev/null
		PULLED+=("$1")
	fi
}

cleanup() {
	local rc=$?
	if [ "$rc" -ne 0 ]; then
		for c in hms hs2 spark cdphms writer impala-catalogd impala-statestored impalad; do
			docker ps -a --format '{{.Names}}' | grep -x "$P-$c" >/dev/null || continue
			echo "--- last lines of $P-$c"
			docker logs --tail 40 "$P-$c" 2>&1 | grep -v -E '^SLF4J|^\s+at ' || true
		done
	fi
	if [ -z "${CDP_KEEP:-}" ]; then
		docker rm -f "$P-hms" "$P-hs2" "$P-spark" "$P-cdphms" "$P-writer" "$P-impala-statestored" \
			"$P-impala-catalogd" "$P-impalad" "$P-impala-client" >/dev/null 2>&1 || true
		docker volume rm "$P-wh" "$P-wh2" >/dev/null 2>&1 || true
		docker network rm "$P-net" >/dev/null 2>&1 || true
		if [ -z "${CDP_KEEP_IMAGES:-}" ] && [ ${#PULLED[@]} -gt 0 ]; then
			docker image rm "${PULLED[@]}" >/dev/null 2>&1 || true
		fi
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

check() { # check <engine> <answers file>
	if diff -u "$HERE/expected.tsv" "$2"; then
		echo "$1: all $(wc -l <"$2" | tr -d ' ') checks match expected.tsv"
	else
		echo "$1: answers differ from expected.tsv" >&2
		return 1
	fi
}

# The answer rows, whatever else a CLI prints around them.
answers() { grep -E '^(accounts|daily|daily_1219|ints|mf_types|mf_groups|raw_accounts|raw_ints)[[:space:]]' | tr -d '\r' | sed 's/[[:space:]]*$//'; }

log "build artio-extract and artio-load for linux/$(docker version -f '{{.Server.Arch}}')"
JARS=${CDP_JAR_DIR:-$WORK/jars}
mkdir -p "$WORK/stage/bin" "$WORK/stage/fixtures" "$JARS"
arch=$(docker version -f '{{.Server.Arch}}')
for m in artio-extract artio-load; do
	(cd "$ROOT/$m" && CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -o "$WORK/stage/bin/$m" "./cmd/$m")
done
python3 "$HERE/seed.py" "$WORK/stage/fixtures/src.db"
cp "$ROOT"/artio-decode/testdata/types.{cpy,dat} "$HERE"/groups.cpy "$HERE"/groups-{1,2}.dat "$WORK/stage/fixtures/"
cp "$HERE/write.sh" "$HERE/read.sql" "$WORK/stage/"

log "fetch the Iceberg runtimes: Spark $ICEBERG, Hive $HIVE_ICEBERG"
fetch() { # fetch <artifact> <version>
	[ -s "$JARS/$1-$2.jar" ] ||
		curl -fsSL --retry 6 --retry-all-errors --retry-delay 10 -o "$JARS/$1-$2.jar" "$MAVEN/$1/$2/$1-$2.jar"
}
fetch iceberg-spark-runtime-3.5_2.12 "$ICEBERG"
for a in iceberg-hive-runtime iceberg-hive3; do fetch "$a" "$HIVE_ICEBERG"; done

log "start the Hive Metastore ($HIVE_IMAGE)"
pull "$HIVE_IMAGE"
pull "$SPARK_IMAGE"
docker network create "$P-net" >/dev/null
docker volume create "$P-wh" >/dev/null
# The warehouse is shared by containers running as different users (hive,
# spark), as an HDFS warehouse is shared by the services of a cluster.
docker run --rm -u 0 -v "$P-wh:/warehouse" --entrypoint chmod "$SPARK_IMAGE" 1777 /warehouse
docker run -d --name "$P-hms" --network "$P-net" --platform linux/amd64 \
	-e SERVICE_NAME=metastore \
	-e SERVICE_OPTS="-Dhive.metastore.warehouse.dir=file:///warehouse" \
	-v "$P-wh:/warehouse" "$HIVE_IMAGE" >/dev/null
docker create --name "$P-hs2" --network "$P-net" --platform linux/amd64 \
	-e SERVICE_NAME=hiveserver2 -e IS_RESUME=true \
	-e SERVICE_OPTS="-Dhive.metastore.uris=thrift://$P-hms:9083" \
	-v "$P-wh:/warehouse" "$HIVE_IMAGE" >/dev/null
# iceberg-hive3 carries the Hive 3 object inspectors for date and timestamp;
# without it Hive 3 fails on any date or timestamptz value inside a Tez task
# (ClassCastException: LocalDate / OffsetDateTime), whoever wrote the table.
for a in iceberg-hive-runtime iceberg-hive3; do
	docker cp "$JARS/$a-$HIVE_ICEBERG.jar" "$P-hs2:/opt/hive/lib/" >/dev/null
done

docker run -d --name "$P-spark" --network "$P-net" -u 0 -v "$P-wh:/warehouse" \
	--entrypoint sleep "$SPARK_IMAGE" infinity >/dev/null
docker exec "$P-spark" mkdir -p /work
docker cp "$WORK/stage/." "$P-spark:/work/" >/dev/null
docker cp "$JARS/iceberg-spark-runtime-3.5_2.12-$ICEBERG.jar" "$P-spark:/opt/spark/jars/" >/dev/null
wait_for "the metastore" 300 docker exec "$P-hms" bash -c 'exec 3<>/dev/tcp/127.0.0.1/9083'

log "write: artio-extract + artio-load through the Hive Metastore catalog"
docker exec "$P-spark" bash /work/write.sh "thrift://$P-hms:9083" file:///warehouse

log "read: Spark $(docker exec "$P-spark" /opt/spark/bin/spark-submit --version 2>&1 | grep -o 'version [0-9.]*' | sed -n 1p) + Iceberg $ICEBERG"
docker exec "$P-spark" /opt/spark/bin/spark-sql -S \
	--conf spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions \
	--conf spark.sql.catalog.spark_catalog=org.apache.iceberg.spark.SparkSessionCatalog \
	--conf spark.sql.catalog.spark_catalog.type=hive \
	--conf "spark.hadoop.hive.metastore.uris=thrift://$P-hms:9083" \
	--conf spark.ui.enabled=false \
	-f /work/read.sql 2>"$WORK/spark.err" | answers >"$WORK/spark.tsv" || { cat "$WORK/spark.err"; exit 1; }
check "spark" "$WORK/spark.tsv"

if [ "$HIVE" = 1 ]; then
	log "read: Hive 3.1.3 through Iceberg $HIVE_ICEBERG's storage handler"
	docker start "$P-hs2" >/dev/null
	beeline() { docker exec "$P-hs2" beeline -u jdbc:hive2://localhost:10000 --silent=true \
		--showHeader=false --outputformat=tsv2 "$@"; }
	wait_for "HiveServer2" 300 beeline -e 'SELECT 1'
	# Row by row through fetch tasks; hive-read.sql says why not aggregates.
	docker cp "$HERE/hive-read.sql" "$P-hs2:/tmp/hive-read.sql" >/dev/null
	beeline -f /tmp/hive-read.sql 2>"$WORK/hive.err" | grep -E '^(accounts|daily|ints|mf_types|mf_groups)[[:space:]]' |
		tr -d '\r' | LC_ALL=C sort >"$WORK/hive.tsv" || true
	if diff -u "$HERE/hive-expected.tsv" "$WORK/hive.tsv"; then
		echo "hive: all $(wc -l <"$WORK/hive.tsv" | tr -d ' ') rows match hive-expected.tsv"
	else
		grep -v -E '^SLF4J|^\s+at ' "$WORK/hive.err" | tail -40
		exit 1
	fi

	# The same data files as a plain Hive Parquet table: Hive 3.1's own Parquet
	# reader (parquet-hadoop-bundle 1.10), no Iceberg involved. Columns resolve
	# by name; every file in the directory is read, including the one the second
	# snapshot load replaced, which only Iceberg knows is gone. loaded_at is left
	# out: Hive 3.1 reads only INT96 timestamps from a plain Parquet table
	# (HIVE-21215, fixed in Hive 4), and an Iceberg file stores INT64 micros.
	log "read: Hive 3.1.3 native Parquet (Parquet 1.10) over the landed files"
	beeline -e "CREATE EXTERNAL TABLE cdp.raw_accounts (id BIGINT, branch SMALLINT, qty INT,
		rate FLOAT, balance DOUBLE, name STRING, photo BINARY, opened STRING, amount STRING,
		load_date DATE) STORED AS PARQUET
		LOCATION 'file:///warehouse/cdp.db/daily/data'" >/dev/null 2>&1
	beeline -e "SELECT 'raw_accounts', count(*), sum(id),
		sum(CASE WHEN name = 'Zoë' AND branch = 20 THEN 1 ELSE 0 END),
		sum(CASE WHEN branch = -32768 AND qty = 2147483647 AND balance = 1e300 THEN 1 ELSE 0 END),
		count(DISTINCT load_date), sum(length(photo))
		FROM cdp.raw_accounts" 2>"$WORK/hive-raw.err" | answers >"$WORK/hive-raw.tsv" || true
	want=$(printf 'raw_accounts\t15\t45\t3\t3\t2\t12')
	if [ "$(cat "$WORK/hive-raw.tsv")" = "$want" ]; then
		echo "hive (parquet 1.10): $(cat "$WORK/hive-raw.tsv")"
	else
		echo "hive (parquet 1.10): got '$(cat "$WORK/hive-raw.tsv")', want '$want'" >&2
		grep -v -E '^SLF4J|^\s+at ' "$WORK/hive-raw.err" | tail -40
		exit 1
	fi
fi

if [ -n "${CDP_IMPALA:-}" ]; then
	# shellcheck source=impala.sh
	. "$HERE/impala.sh"
fi

log "Cloudera Base compatibility: passed"
