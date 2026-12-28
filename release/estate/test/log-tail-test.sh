#!/bin/sh
# lib.sh's pg_tail, against the log of a real Postgres: what "rejoin" counts as a commit that the other side lacks. A wrong 0 would have a database replaced
# that has rows of its own. So of each kind of commit there is one here, begun before the place from which is counted, or after it.
#
#   release/estate/test/log-tail-test.sh
#
# Needs Docker.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
N=log-tail-test-$$
trap 'docker rm -f -v "$N" >/dev/null 2>&1' EXIT
docker run -d --name "$N" -e POSTGRES_PASSWORD=x postgres:17@sha256:1b1eb5b6a5814539681da4115da7c68dba070af277f94e0a771b05d3b2ff4b3a -c max_prepared_transactions=5 >/dev/null
docker cp -q "$HERE/../lib.sh" "$N:/lib.sh"
up() { n=0; until docker exec "$N" psql -U postgres -h 127.0.0.1 -Atqc 'SELECT 1' >/dev/null 2>&1; do n=$((n + 1)); [ "$n" -lt 120 ] || { echo "Postgres does not answer"; exit 1; }; sleep 0.5; done; }
up; docker exec "$N" psql -U postgres -qc 'ALTER SYSTEM SET autovacuum = off' -c "ALTER SYSTEM SET wal_keep_size = '1GB'" -c 'SELECT pg_reload_conf()' >/dev/null
docker exec -i "$N" sh -c 'cat >/tail.sh' <<'X'
PG_VERSION=17; . /lib.sh
pg_tail "$PGDATA" 1 "$1" "$2" 5432 | sed -n 's/^commits=//p'
X
sql() { docker exec -i -e PGOPTIONS='-c client_min_messages=warning' "$N" psql -U postgres -XqAt -v ON_ERROR_STOP=1 "$@"; }
at() { sql -c 'SELECT pg_current_wal_flush_lsn()'; }
tail_of() { docker exec "$N" sh /tail.sh "$1" "$2"; }
fails=0
# counts <want> <what> <before the place> <after it>: in one session. "next" is what comes with the log's own word on the next transaction.
counts() {
	for next in yes no; do
		[ "$1/$next" != none/no ] || continue # Postgres can write that word by itself meanwhile
		sql -c 'DROP TABLE IF EXISTS t, u CASCADE' -c 'CREATE TABLE t (id int PRIMARY KEY, v text)' -c "INSERT INTO t SELECT g, md5(g::text) FROM generate_series(1, 3000) g" -c 'CREATE SEQUENCE IF NOT EXISTS s' -c 'CHECKPOINT'
		c_mark="SELECT pg_current_wal_insert_lsn() \\g /tmp/from
"
		[ $next = no ] || c_mark="$c_mark SELECT pg_log_standby_snapshot() \\g /dev/null
"
		printf '%s\n' "$3" "$c_mark" "$4" | sql >/dev/null; to=$(at)
		from=$(docker exec "$N" cat /tmp/from); got=$(tail_of "$from" "$to")
		want=$1; [ "$want" != none ] || want=0
		if [ "$want" = 0 ] && [ "$got" = 0 ] || { [ "$want" = some ] && [ "${got:-0}" -gt 0 ] 2>/dev/null; }; then echo "ok   $2$([ $next = yes ] || echo ", without that word"): $got"
		else echo "FAIL $2 (next transaction known: $next): '$got', want $want"; fails=$((fails + 1)); fi
	done
}
counts none "an ANALYZE" "" "ANALYZE t;"
counts some "rows written before, and only an ANALYZE after" "BEGIN; INSERT INTO t VALUES (9001, 'x');" "ANALYZE t; COMMIT;"
counts some "rows written before, and only a lock after" "BEGIN; INSERT INTO t VALUES (9001, 'x');" "LOCK TABLE t IN ACCESS EXCLUSIVE MODE; COMMIT;"
counts some "a deletion before, and only an ANALYZE after" "BEGIN; DELETE FROM t WHERE id < 10;" "ANALYZE t; COMMIT;"
counts some "a TRUNCATE before, and only an ANALYZE after" "BEGIN; TRUNCATE t;" "ANALYZE t; COMMIT;"
counts some "a row" "" "INSERT INTO t VALUES (9001, 'x');"
counts some "a change" "" "UPDATE t SET v = 'y' WHERE id = 1;"
counts some "a deletion" "" "DELETE FROM t WHERE id = 1;"
counts some "a row and an ANALYZE in one" "" "BEGIN; INSERT INTO t VALUES (9001, 'x'); ANALYZE t; COMMIT;"
counts some "a row in a subtransaction, and an ANALYZE" "" "BEGIN; SAVEPOINT a; INSERT INTO t VALUES (9001, 'x'); RELEASE a; ANALYZE t; COMMIT;"
counts some "a prepared transaction" "BEGIN; INSERT INTO t VALUES (9001, 'x'); PREPARE TRANSACTION 'p';" "COMMIT PREPARED 'p';"
counts some "a TRUNCATE" "" "TRUNCATE t;"
counts some "a new table" "" "CREATE TABLE u AS SELECT 1 AS a;"
counts some "an index" "" "CREATE INDEX ON t (v);"
counts some "a right" "" "GRANT SELECT ON t TO PUBLIC;"
counts some "a comment" "" "COMMENT ON TABLE t IS 'x';"
counts some "statistics that somebody defined" "" "CREATE STATISTICS x ON id, v FROM t;"

# What Postgres does by itself: after a clean stop, and while it runs.
# own <what>
own() {
	n=0; until [ "$(sql -c "SELECT count(*) FROM pg_stat_user_tables WHERE relname = 't' AND last_autoanalyze > '$since'")" = 1 ]; do n=$((n + 1)); [ "$n" -lt 90 ] || { echo "FAIL $1: Postgres analyzed nothing by itself"; fails=$((fails + 1)); return; }; sleep 1; done
	sleep 2; to=$(at); got=$(tail_of "$from" "$to"); all=$(docker exec -u postgres "$N" sh -c "pg_waldump -p \$PGDATA/pg_wal -s $from -e $to 2>/dev/null | grep -c 'desc: COMMIT'") || true
	[ "$all" -gt 0 ] && [ "$got" = 0 ] && echo "ok   $1: $all commits in the log, and $got that count" || { echo "FAIL $1: $all commits in the log, and '$got' that count"; fails=$((fails + 1)); }
}
last="CREATE TABLE t (id int PRIMARY KEY, v text); INSERT INTO t SELECT g, md5(g::text) FROM generate_series(1, 50000) g; DELETE FROM t WHERE id > 20000"
vacuums() { sql -c "ALTER SYSTEM SET autovacuum_naptime = '1s'" -c "ALTER SYSTEM SET autovacuum = $1" -c 'SELECT pg_reload_conf()' >/dev/null; sleep 2; }
since=$(sql -c 'SELECT now()'); printf 'DROP TABLE t CASCADE; %s;\n' "$last" | sql
sql -c "ALTER SYSTEM SET autovacuum_naptime = '1s'" -c 'ALTER SYSTEM SET autovacuum = on'
docker stop -t 60 "$N" >/dev/null; docker start "$N" >/dev/null; up
stop=$(docker exec -u postgres "$N" sh -c 'pg_controldata' | sed -n 's/^Latest checkpoint location: *//p')
from=""; until [ -n "$from" ]; do sleep 1; from=$(docker exec -u postgres "$N" sh -c "pg_waldump -p \$PGDATA/pg_wal -s $stop -n 2 2>/dev/null" | sed -n '1{/CHECKPOINT_SHUTDOWN/!q;}; 2s/.*lsn: \([^,]*\),.*/\1/p'); done
own "an autovacuum after a clean stop"
vacuums off; since=$(sql -c 'SELECT now()'); printf 'DROP TABLE t; %s;\n' "$last" | sql
from=$(sql -c 'SELECT pg_current_wal_insert_lsn()'); sql -c 'SELECT pg_log_standby_snapshot()' >/dev/null; vacuums on
own "an autovacuum while it runs"
[ "$fails" = 0 ]
