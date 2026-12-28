#!/usr/bin/env bash
# No run writes over a file that an earlier run left at a destination: a table, or whoever reads a mirror, can name
# it. The shipped commands, a SQLite table as the source, Iceberg catalogs in SQLite, and a lake that is a local
# directory and then an S3 server (Versity S3 Gateway, its data in a directory here).
#
#   tests/no-overwrite/run.sh [bin dir]
#
# With no directory the tools are built from this checkout. The gateway is the versitygw on PATH, or comes out of its
# image. It and artio-ship are given a CA in SSL_CERT_FILE, which Go reads on Linux: elsewhere LOCAL_ONLY=1 leaves S3 out.
# After each run every Parquet file that was there before has to have the bytes that it had, and each table the rows
# of every run that committed.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
S3_IMAGE=${S3_IMAGE:-versity/versitygw:v1.11.0}
WORK=$(mktemp -d)
GATEWAY=
cleanup() {
	[ -z "$GATEWAY" ] || kill "$GATEWAY" 2>/dev/null || true
	rm -rf "${WORK:?}"
}
trap cleanup EXIT
BIN=$WORK/bin
mkdir -p "$BIN" "$WORK/data/lake"
if [ -n "${1:-}" ]; then
	cp "$1"/artio-{extract,load,run,ship} "$BIN/"
else
	for t in artio-extract artio-load artio-run artio-ship; do (cd "$REPO/$t" && go build -o "$BIN/$t" "./cmd/$t"); done
fi
mv "$BIN/artio-load" "$BIN/artio-load.real"

die() {
	echo "FAIL: $*" >&2
	[ ! -f "$WORK/log" ] || tail -20 "$WORK/log" >&2
	exit 1
}
# The loader, as LOAD says: it runs, it does not start (its run is killed before it), or the catalog refuses its
# commit once its files are at the destination.
cat >"$BIN/artio-load" <<'EOF'
#!/bin/sh
if [ "$1" = append ] && [ "${LOAD:-}" = killed ]; then kill -9 $PPID; exit 1; fi
exec "$0.real" "$@"
EOF
chmod 755 "$BIN/artio-load"

secret() { (umask 077 && printf '%s' "$2" >"$1"); }
secret "$WORK/dsn" "$WORK/src.db"
KEY=artio SECRET=$(openssl rand -hex 16)

if [ -z "${LOCAL_ONLY:-}" ]; then
	(cd "$WORK" && openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
		-keyout s3.key -out s3.pem 2>/dev/null)
	if gw=$(command -v versitygw); then cp "$gw" "$WORK/versitygw"; else
		c=$(docker create "$S3_IMAGE")
		docker cp -q "$c:/usr/local/bin/versitygw" "$WORK/versitygw"
		docker rm "$c" >/dev/null
	fi
	PORT=${S3_PORT:-17443}
	ROOT_ACCESS_KEY=$KEY ROOT_SECRET_KEY=$SECRET "$WORK/versitygw" --port "127.0.0.1:$PORT" --cert "$WORK/s3.pem" --key "$WORK/s3.key" \
		posix "$WORK/data" >"$WORK/gateway.log" 2>&1 &
	GATEWAY=$!
	export SSL_CERT_FILE=$WORK/s3.pem
	S3="s3.endpoint=https://127.0.0.1:$PORT,s3.region=us-east-1,s3.path-style-access=true,s3.access-key-id=$KEY,s3.secret-access-key=$SECRET"
	secret "$WORK/s3.props" "$S3"
	export ARTIO_S3_PROPS_FILE=$WORK/s3.props # for the mirrors, which artio-extract writes
	for _ in $(seq 50); do
		if curl -s --cacert "$WORK/s3.pem" "https://127.0.0.1:$PORT/" >/dev/null; then break; fi
		sleep 0.1
	done
	secret "$WORK/s3.json" "{\"s3_access_key_id\":\"$KEY\",\"s3_secret_access_key\":\"$SECRET\",\"s3_endpoint\":\"https://127.0.0.1:$PORT\"}"
fi

# rows <n>: the source holds run n's six rows
rows() {
	sqlite3 "$WORK/src.db" "drop table if exists people; create table people (id integer, name text);
		insert into people values (1,'run$1'),(2,'run$1'),(3,'run$1'),(4,'run$1'),(5,'run$1'),(6,'run$1')"
}

# contract <name> <lake> <flow> <parallel> <mirror: no|bare|read>. LANDED is the landed prefix's last directory, and
# QUERY what configures the store behind it.
LANDED=landed QUERY=
contract() {
	local name=$1 lake=$2 flow=$3 parallel=$4 mirror=$5 props c source transfer='' extract='' mirrors=''
	mkdir -p "$WORK/$name" "$DIR/$name/$LANDED" "$DIR/$name/mirror"
	props="sql.driver=sqlite,sql.dialect=sqlite"
	case $lake in s3:*) props="$props,$S3" ;; esac
	for c in main also; do secret "$WORK/$name/$c.props" "$props,warehouse=$lake/$name/wh-$c"; done
	source="{kind: sql, engine: sqlite, dsn_ref: \"file:$WORK/dsn\", table: people}"
	[ "$flow" != transfer-ingest ] || source="{kind: files, path: $WORK/$name/daily.parquet}"
	[ "$parallel" = 1 ] || extract="extract: {parallel: $parallel, partition_column: id}"
	case $flow in *transfer*) transfer="transfer: {provider: s3compat, bucket: lake, dest_path: \"$name/$LANDED\", backend: native, auth_ref: \"file:$WORK/s3.json\"}" ;; esac
	[ "$mirror" = no ] || mirrors="mirrors: [\"$lake/$name/mirror\"]"
	cat >"$WORK/$name/c.yaml" <<YAML
contract: 1
name: $name
source: $source
$transfer
schema: {fields: [{name: id, type: integer, nullable: true}, {name: name, type: text, nullable: true}]}
$extract
destination:
  format: iceberg
  table: raw.people
  landed_prefix: "$lake/$name/$LANDED$QUERY"
  catalog: {provider: sql, uri: "$WORK/$name/main.db", props_ref: "file:$WORK/$name/main.props"}
  $mirrors
  load: {mode: append}
  create_if_absent: true
YAML
	[ "$mirror" != read ] || cat >>"$WORK/$name/c.yaml" <<YAML
  catalogs_also:
    - {name: also, mirror: "$lake/$name/mirror", catalog: {provider: sql, uri: "$WORK/$name/also.db", props_ref: "file:$WORK/$name/also.props"}}
YAML
	printf 'policy: {schema_check: names, on_drift: fail}\nrun: {flow: %s}\n' "$flow" >>"$WORK/$name/c.yaml"
}

daily() { # daily <file>: the sender's file, with the manifest that a transfer-ingest asks for
	PARQ_DSN_FILE=$WORK/dsn "$BIN/artio-extract" sql -driver sqlite -from-table people -table people -out "$1" -manifest "$1.manifest.json" >"$WORK/log" 2>&1 ||
		die "the sender's file"
}
run() ( # run <name>: one run of the contract. In a shell of its own, which says that its run was killed
	"$BIN/artio-run" run -egress permitted -state "$WORK/state" -bin-dir "$BIN" "$WORK/$1/c.yaml" >"$WORK/log" 2>&1
)
keep() { find "$DIR/$1" -name '*.parquet' -type f -exec sha256sum {} + >"$WORK/kept"; }
kept() { # kept <name> <what>: every file there before is as it was
	[ -s "$WORK/kept" ] || return 0
	sha256sum -c --quiet "$WORK/kept" >"$WORK/changed" 2>&1 || die "$1: $2 wrote over $(grep -c FAILED "$WORK/changed") file(s): $(head -n 3 "$WORK/changed")"
}
holds() { # holds <name> <rows>: in each of its tables
	local db meta got
	for db in "$WORK/$1"/*.db; do
		meta=$(sqlite3 "$db" "select metadata_location from iceberg_tables")
		meta=${meta#file://}
		got=$(jq -r '."current-snapshot-id" as $id | .snapshots[] | select(."snapshot-id" == $id) | .summary."total-records"' "${meta/#s3:\/\/lake/$WORK/data/lake}")
		[ "$got" = "$2" ] || die "$1: $(basename "$db" .db) holds $got rows, want $2"
	done
}

# three_runs <name>: three that commit; then one that is killed once it has extracted, one whose files are at the
# destination when the catalog refuses it, and one more that commits.
three_runs() {
	local name=$1 n db
	for n in 1 2 3; do
		rows "$n"
		[ ! -f "$WORK/$name/daily" ] || daily "$WORK/$name/daily.parquet"
		keep "$name"
		run "$name" || die "$name: run $n"
		kept "$name" "run $n"
		holds "$name" $((n * 6))
	done
	rows 4
	[ ! -f "$WORK/$name/daily" ] || daily "$WORK/$name/daily.parquet"
	keep "$name"
	if LOAD=killed run "$name" 2>/dev/null; then die "$name: the run was not killed"; fi
	kept "$name" "the killed run"
	for db in "$WORK/$name"/*.db; do sqlite3 "$db" "create trigger stop before update on iceberg_tables begin select raise(abort, 'refused by the test'); end"; done
	keep "$name"
	if run "$name"; then die "$name: the commit was not refused"; fi
	grep -q 'refused by the test' "$WORK/log" || die "$name: it failed for another reason"
	kept "$name" "the refused run"
	for db in "$WORK/$name"/*.db; do sqlite3 "$db" "drop trigger stop"; done
	holds "$name" 18
	keep "$name"
	run "$name" || die "$name: the run after them"
	kept "$name" "the run after them"
	holds "$name" 24
	echo "ok   $name"
}

# old_layout <name> <file>: before v1.7.0 the table named the transferred file itself, which had one name for every run.
old_layout() {
	local name=$1 file=$2
	rows 0
	daily "$WORK/$name/$file"
	PUSHPARQ_CATALOG_PROPS_FILE="$WORK/$name/main.props" "$BIN/artio-load" append -table-format iceberg -catalog-provider sql -catalog-uri "$WORK/$name/main.db" -table raw.people -create-if-absent \
		-object-prefix "s3://lake/$name/landed" -input-manifest "$WORK/$name/$file.manifest.json" -ingest-manifest "$WORK/$name/old.json" >"$WORK/log" 2>&1 || die "$name: the table of before"
	[ -f "$DIR/$name/landed/$file" ] || die "$name: the table does not name landed/$file"
	rows 1
	[ ! -f "$WORK/$name/daily" ] || daily "$WORK/$name/daily.parquet"
	keep "$name"
	run "$name" || die "$name: the run after the table of before"
	kept "$name" "the run after it"
	holds "$name" 12
	echo "ok   $name: landed/$file, which the table names, is as it was"
}

lakes=local
[ -n "${LOCAL_ONLY:-}" ] || lakes="local s3"
for where in $lakes; do
	if [ "$where" = s3 ]; then LAKE=s3://lake DIR=$WORK/data/lake; else LAKE=file://$WORK/local DIR=$WORK/local; fi
	for parallel in 1 2; do
		for mirror in no bare read; do
			name=$where-direct-$parallel-$mirror
			contract "$name" "$LAKE" direct-ingest "$parallel" "$mirror"
			three_runs "$name"
		done
	done
done
[ -z "${LOCAL_ONLY:-}" ] || exit 0
for parallel in 1 2; do
	for mirror in bare read; do
		name=s3-transfer-$parallel-$mirror
		contract "$name" s3://lake extract-transfer-ingest "$parallel" "$mirror"
		three_runs "$name"
	done
done
contract s3-files s3://lake transfer-ingest 1 no
touch "$WORK/s3-files/daily"
three_runs s3-files
LANDED="raw data" QUERY="?region=us-east-1"
contract s3-blank-and-query s3://lake direct-ingest 2 no
three_runs s3-blank-and-query
contract s3-files-blank-and-query s3://lake transfer-ingest 1 no
touch "$WORK/s3-files-blank-and-query/daily"
three_runs s3-files-blank-and-query
LANDED=landed QUERY=
contract s3-old-transfer s3://lake extract-transfer-ingest 1 no
old_layout s3-old-transfer extract.parquet
contract s3-old-files s3://lake transfer-ingest 1 no
touch "$WORK/s3-old-files/daily"
old_layout s3-old-files daily.parquet
echo "== no run wrote over another's files"
