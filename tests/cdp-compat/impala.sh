# Sourced by run.sh when CDP_IMPALA=1: Impala 4.4 (Cloudera Base 7.3.1 SP3;
# 4.5 for 7.3.5) reading what artio-extract and artio-load wrote, through the
# Iceberg tables and, with Impala's own C++ Parquet reader, as plain Parquet.
#
# Impala's metastore client speaks the Cloudera Hive 3.1.3000 API
# (get_database_req), which Apache Hive 3.1.3's metastore does not have, so
# this stage writes again through the metastore Impala's own quickstart ships:
# Cloudera's Hive 3.1.3000 build. artio-load committing through it is itself
# a check: the metastore a Cloudera cluster runs, not Apache's.
#
# The binary column is read as STRING in the plain table, the way Impala maps
# an unannotated BYTE_ARRAY; the Iceberg tables carry it as BINARY.

IMPALA_HMS_IMAGE=apache/impala:$IMPALA_TAG-impala_quickstart_hms
IMPALA_CLIENT_IMAGE=${CDP_PYTHON_IMAGE:-python:3.11-slim}

log "Impala $IMPALA_TAG: Cloudera Hive 3.1.3000 metastore, statestored, catalogd, impalad"
for svc in impala_quickstart_hms statestored catalogd impalad_coord_exec; do
	pull "apache/impala:$IMPALA_TAG-$svc"
done
pull "$IMPALA_CLIENT_IMAGE"

cat >"$WORK/hms-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>javax.jdo.option.ConnectionURL</name><value>jdbc:derby:;databaseName=/var/lib/hive/metastore/metastore_db;create=true</value></property>
  <property><name>hive.metastore.warehouse.dir</name><value>file:///warehouse/managed</value></property>
  <property><name>hive.metastore.warehouse.external.dir</name><value>file:///warehouse</value></property>
  <property><name>hive.metastore.event.db.notification.api.auth</name><value>false</value></property>
</configuration>
EOF
cat >"$WORK/impala-site.xml" <<EOF
<?xml version="1.0"?>
<configuration>
  <property><name>hive.metastore.uris</name><value>thrift://$P-cdphms:9083</value></property>
</configuration>
EOF

docker volume create "$P-wh2" >/dev/null
docker run --rm -u 0 -v "$P-wh2:/warehouse" --entrypoint chmod "$SPARK_IMAGE" 1777 /warehouse
docker create --name "$P-cdphms" --network "$P-net" --platform linux/amd64 \
	-v "$P-wh2:/warehouse" "$IMPALA_HMS_IMAGE" hms >/dev/null
docker cp "$WORK/hms-site.xml" "$P-cdphms:/opt/hive/conf/hive-site.xml" >/dev/null
docker start "$P-cdphms" >/dev/null
docker run -d --name "$P-writer" --network "$P-net" -u 0 -v "$P-wh2:/warehouse" \
	--entrypoint sleep "$SPARK_IMAGE" infinity >/dev/null
docker exec "$P-writer" mkdir -p /work
docker cp "$WORK/stage/." "$P-writer:/work/" >/dev/null
wait_for "the Cloudera metastore" 300 docker exec "$P-cdphms" bash -c 'exec 3<>/dev/tcp/127.0.0.1/9083'
docker exec "$P-writer" bash /work/write.sh "thrift://$P-cdphms:9083" file:///warehouse

for svc in statestored catalogd impalad_coord_exec; do
	name=$P-impala-${svc%%_*}
	[ "$svc" = impalad_coord_exec ] && name=$P-impalad
	args=(-redirect_stdout_stderr=false -logtostderr -v=1)
	case $svc in
	catalogd) args+=(-hms_event_polling_interval_s=0 "-state_store_host=$P-impala-statestored") ;;
	impalad_coord_exec) args+=(-mem_limit=2gb "-state_store_host=$P-impala-statestored"
		"-catalog_service_host=$P-impala-catalogd") ;;
	esac
	docker create --name "$name" --network "$P-net" --platform linux/amd64 \
		-e JAVA_TOOL_OPTIONS=-Xmx1g -v "$P-wh2:/warehouse" \
		"apache/impala:$IMPALA_TAG-$svc" "${args[@]}" >/dev/null
	docker cp "$WORK/impala-site.xml" "$name:/opt/impala/conf/hive-site.xml" >/dev/null
	docker start "$name" >/dev/null
done
wait_for "impalad" 300 sh -c "docker logs $P-impalad 2>&1 | grep -q 'Impala has started'"

# impala-shell does not build on a current Python; impyla is the same HS2
# protocol.
docker run -d --name "$P-impala-client" --network "$P-net" --entrypoint sleep \
	"$IMPALA_CLIENT_IMAGE" infinity >/dev/null
docker exec "$P-impala-client" pip install -q --disable-pip-version-check --root-user-action=ignore impyla
cat >"$WORK/impq.py" <<'EOF'
import sys
from impala.dbapi import connect
cur = connect(host=sys.argv[1], port=21050, auth_mechanism="NOSASL").cursor()
for q in sys.argv[2:]:
    try:
        cur.execute(q)
        for row in (cur.fetchall() if cur.description else []):
            print("\t".join("" if v is None else str(v) for v in row))
    except Exception as e:  # reported, and judged by the caller
        print("ERROR\t" + " ".join(str(e).split())[:300])
EOF
docker cp "$WORK/impq.py" "$P-impala-client:/impq.py" >/dev/null
impala() { docker exec "$P-impala-client" python /impq.py "$P-impalad" "$@"; }

log "read: Impala $IMPALA_TAG native Parquet over the landed files"
impala "SELECT version()" | head -1
impala "INVALIDATE METADATA" \
	"CREATE EXTERNAL TABLE cdp.raw_accounts (id BIGINT, branch SMALLINT, qty INT, rate FLOAT,
	  balance DOUBLE, name STRING, photo STRING, opened STRING, amount STRING, load_date DATE,
	  loaded_at TIMESTAMP) STORED AS PARQUET LOCATION 'file:///warehouse/cdp.db/daily/data'" >/dev/null
impala "SELECT 'raw_accounts', count(*), sum(id),
	  sum(CASE WHEN name = 'Zoë' AND branch = 20 THEN 1 ELSE 0 END),
	  sum(CASE WHEN branch = -32768 AND qty = 2147483647 AND balance = 1e300 THEN 1 ELSE 0 END),
	  count(DISTINCT load_date), sum(length(photo)),
	  sum(CASE WHEN year(loaded_at) = 2026 THEN 1 ELSE 0 END)
	FROM cdp.raw_accounts" | tee "$WORK/impala-raw.tsv"
want=$(printf 'raw_accounts\t15\t45\t3\t3\t2\t12\t15')
if [ "$(cat "$WORK/impala-raw.tsv")" = "$want" ]; then
	echo "impala $IMPALA_TAG (parquet): the landed files read back"
else
	echo "impala $IMPALA_TAG (parquet): want '$want'" >&2
	exit 1
fi

log "read: Impala $IMPALA_TAG through the Iceberg tables"
queries=()
while IFS= read -r q; do queries+=("$q"); done < <(grep -v '^--' "$HERE/read.sql" |
	tr '\n' ' ' | tr ';' '\n' | sed '/^[[:space:]]*$/d')
impala "${queries[@]}" | tee "$WORK/impala.raw" | answers >"$WORK/impala.tsv" || true
case $IMPALA_TAG in
4.4.*) check "impala $IMPALA_TAG" "$WORK/impala.tsv" || { grep '^ERROR' "$WORK/impala.raw"; exit 1; } ;;
*)
	# Impala 4.5 (Cloudera Base 7.3.5) treats a data file without Iceberg
	# field ids as one migrated from a Hive table, and refuses it in a
	# partitioned table whose partition column is inside the file. The files
	# artio-extract lands carry no field ids (the table's name mapping names
	# their columns), so Impala 4.5 reads the unpartitioned tables and not
	# cdp.daily. README "Supported platforms" states the limit; this holds it
	# to exactly that, so a change either way shows here.
	grep -v -E '^daily' "$HERE/expected.tsv" >"$WORK/expected-45.tsv"
	if diff -u "$WORK/expected-45.tsv" "$WORK/impala.tsv"; then
		echo "impala $IMPALA_TAG: all $(wc -l <"$WORK/impala.tsv" | tr -d ' ') checks on the unpartitioned tables match expected.tsv"
	else
		grep '^ERROR' "$WORK/impala.raw"
		exit 1
	fi
	refused=$(grep -c 'Migrated file file:/warehouse/cdp.db/daily/data/.* has unexpected schema or partitioning' "$WORK/impala.raw" || true)
	if [ "$refused" = 2 ] && [ "$(grep -c '^ERROR' "$WORK/impala.raw")" = 2 ]; then
		echo "impala $IMPALA_TAG: cdp.daily refused as documented (landed files without field ids in a partitioned table)"
	else
		echo "impala $IMPALA_TAG: cdp.daily no longer fails as documented; update README and this check" >&2
		grep '^ERROR' "$WORK/impala.raw"
		exit 1
	fi
	;;
esac
