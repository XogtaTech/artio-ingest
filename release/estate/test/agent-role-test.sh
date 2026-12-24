#!/bin/sh
# roles/orchestra/agent-role.sql against a real PostgreSQL: two Agents on one
# bus, each able to do an Agent's work for its own host and nothing for the
# other's. agent-role-test.py is an Agent and its Master, run from the
# artio-orchestra checkout itself, so this is also the check that a new
# Orchestra release, whose queries may need another right, still fits the role.
# The rest is what a compromised host would try.
#
#   release/estate/test/agent-role-test.sh <artio-orchestra checkout>
#
# Needs docker, and a python with the checkout's dependencies (PYTHON).
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ORCH=${1:?usage: agent-role-test.sh <artio-orchestra checkout>}
ROLE=$HERE/../roles/orchestra
C=estate-agent-role-test-$$
trap 'docker rm -f "$C" >/dev/null 2>&1' EXIT
# The image artio-orchestra's postgres chart runs, by its digest.
docker run -d --name "$C" -e POSTGRES_PASSWORD=pw -e POSTGRES_USER=artio-orchestra -p 127.0.0.1::5432 \
	postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325 >/dev/null
as() { u=$1; shift; docker exec -i "$C" psql -h /var/run/postgresql -X -q -A -t -v ON_ERROR_STOP=1 -U "$u" -d artio-orchestra "$@"; }
# It listens on TCP only once it has finished creating the database.
for _ in $(seq 1 60); do docker exec "$C" pg_isready -q -h 127.0.0.1 && break; sleep 1; done
at=$(docker port "$C" 5432/tcp | sed -n 1p)
orchestra() { "${PYTHON:-python3}" "$HERE/agent-role-test.py" "$ORCH" "postgresql://artio-orchestra:pw@$at/artio-orchestra" "$@"; }

orchestra master
give() {
	{
		printf '\\set agent %s\n\\set agent_role agent_%s\n\\set tenant lab\n\\set password pw\n' "$1" "$1"
		sed -e "/^\\\\ir /r $ORCH/deploy/postgres/bus-agent-grants.sql" -e '/^\\ir /d' "$ROLE/agent-role.sql"
	} | as artio-orchestra >/dev/null
}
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
as artio-orchestra -c "ALTER TABLE agent_executions ADD COLUMN later text"
check "a column a later release adds reaches it" "$(as agent_src-1 -c 'SELECT count(later) FROM agent_executions')" 0
[ "$fails" = 0 ] || exit 1
