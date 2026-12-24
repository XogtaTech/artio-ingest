"""agent-role-test.sh's half that is Orchestra's own code: the bus and the
journal an Agent opens, from the checkout under test.

  agent-role-test.py <checkout> <owner DSN> master             the Master starts
  agent-role-test.py <checkout> <owner DSN> agents <agent DSN> an Agent works
"""
import pathlib
import sys
from datetime import datetime, timedelta, timezone

checkout, owner, step = sys.argv[1:4]
for source in [*pathlib.Path(checkout, "libs").glob("*/src"), pathlib.Path(checkout, "agent/src")]:
    sys.path.insert(0, str(source))

import psycopg  # noqa: E402
from artio_orchestra_core import RuntimeType  # noqa: E402
from artio_orchestra_kafka.postgres_bus import PostgresBus  # noqa: E402
from artio_orchestra_kafka.postgres_retry import PostgresConsumerRetryStore  # noqa: E402
from artio_orchestra_kafka.retry import ConsumerRetrySettings  # noqa: E402
from artio_orchestra_agent.postgres_execution_store import PostgresExecutionStore  # noqa: E402

LAB = "artio-orchestra.lab."
OWN, OTHER = LAB + "src-1.work.dispatch", LAB + "src2.work.dispatch"
GROUP = "artio-orchestra-agent-src-1"
failed = False


def check(what, got, want):
    global failed
    failed = failed or got != want
    print("ok   " + what if got == want else "FAIL {}: got {!r}, want {!r}".format(what, got, want))


def refused(what, call):
    try:
        call()
    except psycopg.errors.InsufficientPrivilege:
        check(what + " is refused", True, True)
    else:
        check(what + " is refused", "allowed", True)


master = PostgresBus(owner, idle_pause_seconds=0, agent_journal=True)
if step == "master":
    sys.exit()

agent_dsn = sys.argv[4]
first, second = (master.publish(OWN, "src-1", b"work").offset for _ in range(2))
master.publish(OTHER, "src2", b"work")
master.publish(LAB + "src-1.control", "src-1", b"stop")

bus = PostgresBus(agent_dsn, idle_pause_seconds=0, lease_seconds=1)
one = bus.poll(OWN, GROUP)
check("an Agent claims its own host's work", one and one.offset, first)
two = bus.poll(OWN, GROUP)
check("and the next", two and two.offset, second)
bus.acknowledge(two, GROUP)
bus.acknowledge(one, GROUP)
check("and acknowledges both, in either order", master.lag(OWN, GROUP), 0)
check("it hears a cancellation", bool(bus.poll(LAB + "src-1.control", GROUP + "-control")), True)
check("it does not see another host's work", bus.poll(OTHER, GROUP), None)
for topic in ("outcomes", "child-heartbeats", "dead-letter"):
    sent = bus.publish(LAB + topic, "src-1", b"news")
    got = master.poll(LAB + topic, "master-" + topic)
    check("what it publishes to {} reaches the Master".format(topic), got and got.offset, sent.offset)
refused("work for another host", lambda: bus.publish(OTHER, "src2", b"x"))
refused("work for its own host", lambda: bus.publish(OWN, "src-1", b"x"))
refused("an outcome for another host", lambda: bus.publish(LAB + "outcomes", "src2", b"x"))
master.publish(OWN, "src-1", b"more")
refused("a claim in another Agent's name", lambda: bus.poll(OWN, "artio-orchestra-agent-src2"))

now = datetime.now(timezone.utc)
runs = PostgresExecutionStore(agent_dsn)
runs.start("m", "r", RuntimeType.SHELL, now)
runs.complete("m", now)
check("it keeps its journal of runs", runs.purge_completed(now + timedelta(days=1)), 1)
runs.start("m", "r", RuntimeType.SHELL, now)
retries = PostgresConsumerRetryStore(agent_dsn)
retries.record_failure(one, GROUP, ValueError("x"), now, ConsumerRetrySettings())
retries.complete(one, GROUP, now)
check("and of retries", retries.purge_completed(now + timedelta(days=1)), 1)
sys.exit(failed)
