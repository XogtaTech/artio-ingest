#!/usr/bin/env bash
# The qualification's transformation part: Artio ETL on the tables that Artio
# Run landed, and every answer compared with one that was worked out without it.
#
#   transform.sh <directory for the evidence>
#
#   15  a database and the lake joined, bad rows set aside, revenue to the cent
#   16  runs that fail change nothing: a rule, a source, a catalog, a kill
#   17  a history of three days, with who changed, left and came back
#
# Each step writes a line to steps.tsv there, as qualify.sh's own do; it calls
# this script, which also runs by itself. A step that could not run says so
# and is no pass, and a step after one that failed does not run.
#
# It needs the rig (rig.sh up), the tools (ARTIO_BIN, default: where artio-run
# is) and Python with deploy/scale/ci/requirements.txt. The pipelines and the
# source's data are in fixtures/etl; transform.py works out the answers.
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out=${1:?transform.sh: where does the evidence go}
mkdir -p "$out"; out=$(cd "$out" && pwd)
log="$out/transform.log"; : > "$log"
fixtures="$root/qualification/fixtures"
titles=(
	"transformation: a database and the lake joined, bad rows set aside, exact sums"
	"transformation: a run that fails or is killed changes nothing"
	"transformation: a history of who changed, left and came back"
)
# Less than the shipments need, so that the join has to go to disk. One worker
# and small shards, or the machine's cores would decide how much is held.
small=(--memory 64MiB --shard-size 4MiB --join-workers 1)

record() { # record <id> <verdict> <detail>
	printf '%s\t%s\t%s\t%s\n' "$1" "$2" "${titles[$1 - 15]}" "$3" >> "$out/steps.tsv"
	printf '  %-7s %s\n' "$2" "${titles[$1 - 15]}"
}
not_run() { for id in 15 16 17; do record "$id" "NOT RUN" "$1"; done; exit 0; }

for c in docker python3 curl; do command -v $c > /dev/null || not_run "$c is not here"; done
python3 -c 'import pyarrow, fastavro' 2> /dev/null || not_run "python3 lacks pyarrow or fastavro: deploy/scale/ci/requirements.txt"
ARTIO_BIN=${ARTIO_BIN:-$(dirname "$(command -v artio-run || echo /nonexistent/x)")}
for t in artio-run artio-etl; do [ -x "$ARTIO_BIN/$t" ] || not_run "$t is not here; set ARTIO_BIN"; done
catalog_up() { curl -fsS -m 5 -o /dev/null "http://127.0.0.1:8282/v1/config?warehouse=s3://warehouse/"; }
catalog_up 2> /dev/null || not_run "the rig is not up; start it with qualification/rig.sh up"

W=$(mktemp -d); export QUAL_ETL_WORK=$W
mkdir "$W/spill" "$W/runs"
# What the rig's own compose.yaml has, in files that only this user reads.
(
	umask 077
	printf '%s\n' "postgres://postgres:qualification@127.0.0.1:55432/source?sslmode=disable" > "$W/dsn"
	printf '{"connections": {"source": {"url": "%s"}}}\n' "$(cat "$W/dsn")" > "$W/connections.json"
	cat > "$W/catalogs.json" <<-'JSON'
		{"lake": {"kind": "rest", "access": "readwrite", "warehouse": "s3://warehouse/", "properties": {
		  "uri": "http://127.0.0.1:8282", "s3.endpoint": "http://127.0.0.1:9100", "s3.region": "us-east-1",
		  "s3.access-key-id": "minioadmin", "s3.secret-access-key": "minioadmin", "s3.path-style-access": "true"}}}
	JSON
)

# As in vaults.sh: what a step says when it fails is the check that failed, and
# the command stands on a line of its own, since bash ignores "set -e" before
# an && or an ||, and after an "if".
must() { # must <what> <command...>
	local what=$1 rc; shift
	printf '\n### %s\n' "$what" >> "$log"
	"$@" >> "$log" 2>&1
	rc=$?
	[ $rc -eq 0 ] || { printf '%s' "$what" > "$W/why"; exit 1; }
}
refused() { ! "$@"; }
ask() { python3 "$root/qualification/transform.py" "$@"; }
said() { cat "$W/said"; }
etl() { # etl <pipeline> [flags]: artio-etl's own exit code; its result is $W/result.json
	local doc="$fixtures/etl/$1.pipeline.json" rc=0; shift
	[ -z "${DOCUMENT:-}" ] || doc=$DOCUMENT
	"$ARTIO_BIN/artio-etl" run --file "$doc" --connections-file "$W/connections.json" --catalogs-file "$W/catalogs.json" \
		--warehouse "$W/runs" --spill-dir "$W/spill" "$@" > "$W/result.json" || rc=$?
	cat "$W/result.json"
	return $rc
}
result() { python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(eval(sys.argv[2], {"d": d}))' "$W/result.json" "$1"; }
is() { [ "$(result "$1")" = "$2" ]; }
psql() { docker exec -i qual-source psql -q -U postgres -d source -v ON_ERROR_STOP=1; }
up_again() { for _ in $(seq 1 60); do ! "$@" 2> /dev/null || return 0; sleep 1; done; return 1; }
source_up() { docker exec qual-source pg_isready -h 127.0.0.1 -U postgres -d source; }
no_table() { curl -fsS -o /dev/null -X DELETE "http://127.0.0.1:8282/v1/namespaces/qual/tables/$1?purgeRequested=true" 2> /dev/null || true; }
land_customers() { # by Artio Run, unless the steps before this one did
	! curl -fsS -o /dev/null http://127.0.0.1:8282/v1/namespaces/qual/tables/customers 2> /dev/null || return 0
	psql < "$fixtures/seed.sql" &&
		env QUAL_DSN_FILE="$W/dsn" AWS_ACCESS_KEY_ID=minioadmin AWS_SECRET_ACCESS_KEY=minioadmin AWS_REGION=us-east-1 \
			AWS_ENDPOINT_URL_S3=http://127.0.0.1:9100 "$ARTIO_BIN/artio-run" run "$fixtures/customers.yaml" -state "$W/state" -bin-dir "$ARTIO_BIN"
}
spill_is_empty() { [ -z "$(ls -A "$W/spill")" ]; }
a_day() { etl register --param "day=$1" --param "taken_at=2026-09-0$1 12:00:00"; }

# -------------------------------------------------------------------- steps --
step_15() {
	local wrong
	must "the customers are in the lake" land_customers
	must "and they are the source's" ask customers
	must "the source has its orders" psql < "$fixtures/etl/orders.sql"
	for t in orders_settled orders_rejected daily_revenue register_history; do no_table $t; done
	must "the orders' pipeline runs" etl orders
	must "every row was read" is 'max(v["totalRows"] for v in d["qualityViolations"])' "$(echo 'copy (select count(*) from orders) to stdout' | psql)"
	must "the silver table is right" ask orders
	settled=$(said)
	must "the rows that are wrong were set aside" ask rejected "$(result 'd["runId"]')"
	wrong=$(said)
	must "the revenue's pipeline runs" etl revenue
	must "the gold table is right" ask revenue
	must "it runs again in less memory than it needs" etl revenue "${small[@]}"
	must "and says that it went to disk" is 'len(d.get("spilled", []))' 1
	must "and gives the same table" ask revenue
	must "and left nothing on the disk" spill_is_empty
	must "the orders' pipeline runs again" etl orders
	must "and gives the same table, not twice the rows" ask orders
	echo "$settled joined to the customers in the lake, $wrong; $(ask revenue > /dev/null; said). All of it as the source database works it out itself, the same when run again, and the same in less memory than the join needs" > "$W/passed"
}

killed_in_the_middle() { # 0 when the run was at work, with rows on the disk, when it was killed
	local pid rc=0 doc="$fixtures/etl/revenue.pipeline.json"
	"$ARTIO_BIN/artio-etl" run --file "$doc" --connections-file "$W/connections.json" --catalogs-file "$W/catalogs.json" \
		--warehouse "$W/runs" --spill-dir "$W/spill" "${small[@]}" & pid=$!
	for _ in $(seq 1 1000); do
		[ "$(du -sk "$W/spill" | cut -f1)" -lt 4096 ] || break
		sleep 0.01
	done
	kill -9 $pid 2> /dev/null || { echo "the run had ended before it was killed"; return 1; }
	wait $pid || rc=$?
	echo "the run ended with $rc; it left $(du -sh "$W/spill" | cut -f1) on the disk"
	[ $rc -eq 137 ] && ! spill_is_empty
}
unreadable() { # a carrier's name is in most rows that went to disk
	! grep -r -a -q 'carrier [0-9]' "$W/spill"
}
strict() { # the orders' pipeline, told to stop at a wrong row
	sed 's/"onFailure": "quarantine"/"onFailure": "fail"/' "$fixtures/etl/orders.pipeline.json" > "$W/strict.json"
	! cmp -s "$W/strict.json" "$fixtures/etl/orders.pipeline.json" || return 2
	DOCUMENT="$W/strict.json" etl orders
}
step_16() {
	must "the history's first day is loaded" a_day 1
	must "the tables' snapshots are kept" ask remember
	must "a run that is to stop at a wrong row stops" refused strict
	must "and says why" is 'd["error"]["code"]' QUALITY_VIOLATION
	must "and the wrong rows are on record all the same" ask rejected "$(result 'd["runId"]')"
	must "no table changed after the wrong rows" ask unchanged
	must "the source is stopped" docker stop qual-source
	must "a run without its source fails" refused etl orders
	must "the source is back" docker start qual-source
	must "the source is ready" up_again source_up
	must "no table changed without the source" ask unchanged
	must "the catalog is stopped" docker stop qual-catalog
	must "a run without its catalog fails" refused etl revenue
	must "the catalog is back" docker start qual-catalog
	must "the catalog is ready" up_again catalog_up
	must "no table changed without the catalog" ask unchanged
	must "a run is killed with its rows on the disk" killed_in_the_middle
	must "nobody can read what it left there" unreadable
	must "no table changed after the kill" ask unchanged
	must "the same run goes through" etl revenue "${small[@]}"
	must "and gives the right table" ask revenue
	must "and cleared away what the killed one had left" spill_is_empty
	echo "a run that met wrong rows with the order to stop, one without its source, one without its catalog and one killed in the middle: each failed and left every table at its snapshot. What the killed one left on the disk is encrypted, and the next run removed it and gave the right answer" > "$W/passed"
}

step_17() {
	local day
	no_table register_history
	for day in 1 2 3; do
		must "day $day is loaded" a_day $day
		must "the history is right after day $day" ask history $day
	done
	must "day 3 is loaded again" a_day 3
	must "and adds nothing" is 'd["merges"][0]["rowsWritten"]' 0
	must "the history is as it was" ask history 3
	must "day 2, after day 3, is refused" refused a_day 2
	must "as too late" is 'd["error"]["code"]' LATE_ARRIVAL
	must "and the history is still right" ask history 3
	echo "$(said), each version right from its first to its last moment. A day loaded twice adds nothing, and a day that comes too late is refused" > "$W/passed"
}

# Whatever was stopped runs again when this ends, however it ends.
trap 'docker start qual-source qual-catalog > /dev/null 2>&1; rm -rf "$W"' EXIT
failed=""
for id in 15 16 17; do
	if [ -n "$failed" ]; then record "$id" "NOT RUN" "step $failed failed"; continue; fi
	rm -f "$W/passed" "$W/why"; began=$(date +%s)
	printf '\n\n==== step %s: %s\n' "$id" "${titles[$id - 15]}" >> "$log"
	("step_$id")
	rc=$?
	if [ $rc -eq 0 ] && [ -s "$W/passed" ]; then
		record "$id" PASS "$(cat "$W/passed") ($(($(date +%s) - began)) s)"
	else
		failed=$id
		record "$id" FAIL "not so: $(cat "$W/why" 2> /dev/null || echo "the step ended without a word"). See $log"
	fi
done
[ -z "$failed" ]
