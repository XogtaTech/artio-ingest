#!/bin/sh
# roles/orchestra/agent-role.sql against a real PostgreSQL: two Agents on one
# bus, each able to do an Agent's work for its own host and nothing for the
# other's. The statements are the ones the bus sends (PostgresBus publish and
# poll) and the ones a compromised host would try.
#
#   release/estate/test/agent-role-test.sh <artio-orchestra checkout>
#
# Needs docker. The tables and the grants come from the checkout, so this is
# also the check that a new Orchestra release still fits the role.
set -eu
HERE=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ORCH=${1:?usage: agent-role-test.sh <artio-orchestra checkout>}
ROLE=$HERE/../roles/orchestra
C=estate-agent-role-test-$$
trap 'docker rm -f "$C" >/dev/null 2>&1' EXIT
# The image artio-orchestra's postgres chart runs, by its digest.
docker run -d --name "$C" -e POSTGRES_PASSWORD=x -e POSTGRES_USER=artio-orchestra --network none \
	postgres:17-alpine@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325 >/dev/null
as() { u=$1; shift; docker exec -i -e PGOPTIONS='-c client_min_messages=warning' "$C" psql -h /var/run/postgresql -X -q -A -t -v ON_ERROR_STOP=1 -U "$u" -d artio-orchestra "$@"; }
for _ in $(seq 1 60); do as artio-orchestra -c 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done
# The server restarts once after it creates the database; ask twice.
sleep 2; as artio-orchestra -c 'SELECT 1' >/dev/null

# The bus's own DDL: every CREATE statement its two modules hold as a constant.
python3 - "$ORCH" <<'PY' | as artio-orchestra
import ast, pathlib, sys
package = pathlib.Path(sys.argv[1], "libs/artio_orchestra_kafka/src/artio_orchestra_kafka")
for module in ("postgres_bus.py", "postgres_schema.py"):
    for node in ast.parse((package / module).read_text()).body:
        value = getattr(node, "value", None)
        if isinstance(node, ast.Assign) and isinstance(value, ast.Constant) and "CREATE " in str(value.value):
            print(value.value + ";")
PY
give() {
	{
		printf '\\set agent %s\n\\set agent_role agent_%s\n\\set tenant lab\n\\set password %s\n' "$1" "$1" pw
		sed -e "/^\\\\ir /r $ORCH/deploy/postgres/bus-agent-grants.sql" -e '/^\\ir /d' "$ROLE/agent-role.sql"
	} | as artio-orchestra >/dev/null
}
give src-1; give src2
give src-1   # and again, as a second install does

fails=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fails=$((fails + 1)); fi; }
refused() { what=$1; shift; if out=$("$@" 2>&1); then echo "FAIL $what: allowed ($out)"; fails=$((fails + 1)); else echo "ok   $what is refused"; fi; }
publish() { as "$1" -c "INSERT INTO artio_orchestra_bus_messages (topic, key, payload) VALUES ('artio-orchestra.lab.$2', '$3', 'x') RETURNING offset_id"; }
claim() {
	as "$1" -c "WITH c AS (SELECT m.offset_id, m.topic, m.key FROM artio_orchestra_bus_messages m WHERE m.topic = 'artio-orchestra.lab.$2.work.dispatch' ORDER BY 1 LIMIT 1 FOR UPDATE OF m SKIP LOCKED),
		l AS (INSERT INTO artio_orchestra_bus_leases (topic, consumer_group, offset_id, owner, lease_expires_at) SELECT topic, 'artio-orchestra-agent-$3', offset_id, 'me', now() FROM c
			ON CONFLICT (topic, consumer_group, offset_id) DO UPDATE SET owner = 'me' RETURNING offset_id)
		SELECT m.key FROM l JOIN artio_orchestra_bus_messages m USING (offset_id)"
}
for h in src-1 src2; do publish artio-orchestra "$h.work.dispatch" "$h" >/dev/null; done

check "an Agent claims its own host's work" "$(claim agent_src-1 src-1 src-1)" src-1
check "and again, its lease its own to renew" "$(claim agent_src-1 src-1 src-1)" src-1
check "it does not see another host's" "$(claim agent_src-1 src2 src-1)" ""
check "it sees its own project's messages only" "$(as agent_src-1 -c 'SELECT DISTINCT key FROM artio_orchestra_bus_messages')" src-1
publish agent_src-1 outcomes src-1 >/dev/null && echo "ok   it reports how a job went"
publish agent_src-1 child-heartbeats src-1 >/dev/null && echo "ok   it says it is alive"
refused "work for another host" publish agent_src-1 src2.work.dispatch src2
refused "work for its own host" publish agent_src-1 src-1.work.dispatch src-1
refused "an outcome for another host" publish agent_src-1 outcomes src2
refused "a claim in another Agent's name" claim agent_src-1 src-1 src2
refused "a changed message" as agent_src-1 -c "UPDATE artio_orchestra_bus_messages SET payload = 'y'"
refused "a deleted message" as agent_src-1 -c "DELETE FROM artio_orchestra_bus_messages"
refused "a table of its own" as agent_src-1 -c "CREATE TABLE t (a int)"
refused "another Agent's journal" as agent_src-1 -c 'SELECT * FROM "agent_src2".agent_executions'
refused "the shared journal" as agent_src-1 -c 'SELECT * FROM public.agent_executions'
as agent_src-1 -c "INSERT INTO agent_executions (message_id, run_id, runtime_type, started_at, status) VALUES ('m', 'r', 'SHELL', now(), 'ACTIVE') ON CONFLICT (message_id) DO NOTHING"
check "its journal is its own" "$(as artio-orchestra -c 'SELECT tableoid::regclass FROM agent_executions')" '"agent_src-1".agent_executions'
as artio-orchestra -c "ALTER TABLE agent_executions ADD COLUMN later text"
check "a column a later release adds reaches it" "$(as agent_src-1 -c 'SELECT count(later) FROM agent_executions')" 0
check "the Master still sees every message" "$(as artio-orchestra -c 'SELECT count(*) FROM artio_orchestra_bus_messages')" 4
[ "$fails" = 0 ] || exit 1
