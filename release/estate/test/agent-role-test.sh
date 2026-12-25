#!/bin/sh
# roles/orchestra/agent-role.sql against a real PostgreSQL: two Agents on one
# bus, each able to do an Agent's work for its own host and nothing for the
# other's. agent-role-test.py is an Agent and its Master, run from the
# artio-orchestra checkout itself, so this is also the check that a new
# Orchestra release, whose queries may need another right, still fits the role.
# The rest is what a compromised host would try.
#
#   release/estate/test/agent-role-test.sh <artio-orchestra checkout> [<earlier checkout>]
#
# With an earlier checkout the roles are made on its schema first, then the
# Master is upgraded and they are made again, as an estate's upgrade does.
#
# Needs docker, and a python with the checkout's dependencies (PYTHON).
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ORCH=${1:?usage: agent-role-test.sh <artio-orchestra checkout> [<earlier checkout>]}
NEW=$ORCH OLD=${2:-}
ROLE=$HERE/../roles/orchestra
C=estate-agent-role-test-$$
trap 'docker rm -f -v "$C" >/dev/null 2>&1' EXIT
# The image artio-orchestra's postgres chart runs, by its digest.
docker run -d --name "$C" -e POSTGRES_PASSWORD=pw -e POSTGRES_USER=artio-orchestra -p 127.0.0.1::5432 \
	postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325 >/dev/null
as() { u=$1; shift; docker exec -i "$C" psql -h /var/run/postgresql -X -q -A -t -v ON_ERROR_STOP=1 -U "$u" -d artio-orchestra "$@"; }
# It listens on TCP only once it has finished creating the database.
for _ in $(seq 1 60); do docker exec "$C" pg_isready -q -h 127.0.0.1 && break; sleep 1; done
at=$(docker port "$C" 5432/tcp | sed -n 1p)
orchestra() { "${PYTHON:-python3}" "$HERE/agent-role-test.py" "$ORCH" "postgresql://artio-orchestra:pw@$at/artio-orchestra" "$@"; }

give() {
	{
		printf '\\set agent %s\n\\set agent_role agent_%s\n\\set tenant lab\n\\set password pw\n' "$1" "$1"
		sed -e "/^\\\\ir /r $ORCH/deploy/postgres/bus-agent-grants.sql" -e '/^\\ir /d' "$ROLE/agent-role.sql"
	} | as artio-orchestra >/dev/null
}
if [ -n "$OLD" ]; then ORCH=$OLD; orchestra master; give src-1; give src2; ORCH=$NEW; fi
orchestra master
give src-1; give src2
give src-1   # and again, as a second install does

fails=0
orchestra agents "postgresql://agent_src-1:pw@$at/artio-orchestra" || fails=1
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
refused() { what=$1; shift; if out=$("$@" 2>&1); then echo "FAIL $what: allowed ($out)"; fails=$((fails + 1)); else echo "ok   $what is refused"; fi; }
check "it sees its own project's messages only" "$(as agent_src-1 -c 'SELECT DISTINCT key FROM artio_orchestra_bus_messages')" src-1
refused "a changed message" as agent_src-1 -c "UPDATE artio_orchestra_bus_messages SET payload = 'y'"
refused "a deleted message" as agent_src-1 -c "DELETE FROM artio_orchestra_bus_messages"
refused "a table of its own" as agent_src-1 -c "CREATE TABLE t (a int)"
refused "another Agent's journal" as agent_src-1 -c 'SELECT * FROM "agent_src2".agent_executions'
refused "the shared journal" as agent_src-1 -c 'SELECT * FROM public.agent_executions'
check "its journal is its own" "$(as artio-orchestra -c 'SELECT tableoid::regclass FROM agent_executions')" '"agent_src-1".agent_executions'
# The purges look for what is old in a journal that holds much that is not.
indexes() { as artio-orchestra -c "SELECT tablename || CASE WHEN indexdef LIKE 'CREATE UNIQUE%' THEN ' unique' ELSE '' END || substring(indexdef FROM ' USING .*') FROM pg_indexes WHERE schemaname = '$1' AND left(tablename, 6) = 'agent_' ORDER BY 1"; }
check "its journal has every index the Master's has" "$(indexes agent_src-1)" "$(indexes public)"
if indexes public | grep -q "agent_executions USING btree (completed_at)"; then
	as artio-orchestra -c "INSERT INTO \"agent_src-1\".agent_executions (message_id, run_id, runtime_type, started_at, status, completed_at)
		SELECT 'x' || n, 'r', 'SHELL', now(), 'COMPLETED', now() FROM generate_series(1, 20000) n" -c 'ANALYZE "agent_src-1".agent_executions'
	check "and its purge reads the one for finished runs" "$(as agent_src-1 -c "EXPLAIN SELECT ctid FROM agent_executions
		WHERE status = 'COMPLETED' AND completed_at < now() - interval '30 days' ORDER BY completed_at LIMIT 1000" | grep -c 'Index Scan using agent_executions_completed_at_idx')" 1
fi
as artio-orchestra -c "ALTER TABLE agent_executions ADD COLUMN later text"
check "a column a later release adds reaches it" "$(as agent_src-1 -c 'SELECT count(later) FROM agent_executions')" 0
[ "$fails" = 0 ] || exit 1
