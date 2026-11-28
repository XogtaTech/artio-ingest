"""Guessing a password gets slower; mistyping one does not get punished.

Every Basic request performs a real LDAP bind and nothing throttled them, so
the API was a route for spraying passwords at the corporate directory — and,
more usefully to an attacker who does not care about getting in, a route for
tripping the directory's own lockout policy against every named user. That is
a denial of service against the company rather than against this API, and it
is why the per-username counter exists: an ingress rate limiter cannot keep
it, because an ingress does not know which account was tried.
"""

import pytest

from artio_ingest_api import auth as A


@pytest.fixture(autouse=True)
def _clean():
    A._FAILURES.clear()
    yield
    A._FAILURES.clear()


def test_a_few_wrong_passwords_cost_nothing():
    """Fat fingers are not an attack."""
    for _ in range(A._FREE_ATTEMPTS - 1):
        A.record_bind_failure("203.0.113.7", "alice")

    assert A.bind_delay("203.0.113.7", "alice") == 0.0


def test_persistence_gets_slower():
    for _ in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure("203.0.113.7", "alice")

    assert A.bind_delay("203.0.113.7", "alice") > 0


def test_one_source_spraying_many_accounts_is_slowed():
    """The per-address counter. Each username is fresh, the source is not."""
    for i in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure("203.0.113.7", f"user{i}")

    assert A.bind_delay("203.0.113.7", "someone-new") > 0


def test_many_sources_targeting_one_account_are_slowed():
    """The per-username counter, and the half an ingress cannot do.

    A distributed attempt to lock out one person shows a different address
    every time, so an address counter never trips. What is constant is the
    account being attacked.
    """
    for i in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure(f"203.0.113.{i}", "alice")

    assert A.bind_delay("198.51.100.1", "alice") > 0


def test_the_delay_is_capped():
    """A lockout would be the denial of service the attacker wanted.

    Unbounded backoff hands over voluntarily what the directory's own lockout
    policy would have been tricked into doing.
    """
    for _ in range(200):
        A.record_bind_failure("203.0.113.7", "alice")

    assert A.bind_delay("203.0.113.7", "alice") == A._MAX_DELAY


def test_a_correct_password_ends_the_penalty():
    """Or the counter is a punishment rather than a brake."""
    for _ in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure("203.0.113.7", "alice")
    assert A.bind_delay("203.0.113.7", "alice") > 0

    A.clear_bind_failures("203.0.113.7", "alice")

    assert A.bind_delay("203.0.113.7", "alice") == 0.0


def test_failures_are_forgotten_after_the_window():
    """Yesterday's typo does not slow today's login."""
    now = 1000.0
    for _ in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure("203.0.113.7", "alice", now=now)

    assert A.bind_delay("203.0.113.7", "alice", now=now + A._FAILURE_WINDOW + 1) == 0.0


def test_usernames_are_matched_case_insensitively():
    """Or Alice and alice are two budgets for one account."""
    for _ in range(A._FREE_ATTEMPTS + 3):
        A.record_bind_failure("203.0.113.7", "Alice")

    assert A.bind_delay("203.0.113.7", "alice") > 0


def test_the_delay_grows_across_real_requests_and_precedes_each_bind(monkeypatch, tmp_path):
    """Driven through the middleware, not read out of the source.

    The first version of this compared the position of asyncio.sleep against
    _check_ldap in the text and passed happily when the sleep was disabled with
    `if False:`. The second tried to intercept asyncio.sleep, which does not
    take under TestClient's event loop — every call it saw was Starlette's own
    sleep(0).

    So this observes the two things that actually matter and can be observed:
    the delay is computed from accumulated request state and grows once the
    free attempts are spent, and it is computed before the bind it is meant to
    precede. A delay applied afterwards would rate-limit the response rather
    than the attack.
    """
    import importlib

    from fastapi.testclient import TestClient

    order, delays = [], []
    real_delay = A.bind_delay

    def watched(source, username, now=None):
        d = real_delay(source, username, now)
        order.append(("delayed", d))
        delays.append(d)
        return d

    monkeypatch.setattr(A, "bind_delay", watched)
    monkeypatch.setattr(A, "_check_ldap",
                        lambda u, p: (order.append(("bound", u)), (False, ()))[1])
    monkeypatch.setenv("ARTIO_AUTH", "basic")
    monkeypatch.setenv("ARTIO_SESSION_KEY", "k" * 48)
    monkeypatch.setenv("ARTIO_ADMIN_GROUP", "artio-admins")
    monkeypatch.setenv("ARTIO_STATE_DIR", str(tmp_path))
    from artio_ingest_api import app as app_module
    importlib.reload(app_module)
    client = TestClient(app_module.app, client=("203.0.113.7", 4242))

    for _ in range(A._FREE_ATTEMPTS + 2):
        client.get("/v1/drafts", auth=("alice", "wrong"))

    assert delays[:A._FREE_ATTEMPTS] == [0.0] * A._FREE_ATTEMPTS, (
        "a delay was imposed inside the free attempts")
    assert delays[A._FREE_ATTEMPTS] > 0, "the throttle never engaged"
    assert delays[-1] > delays[A._FREE_ATTEMPTS], "the delay does not grow"

    kinds = [k for k, _ in order]
    assert kinds == ["delayed", "bound"] * (A._FREE_ATTEMPTS + 2), (
        "every bind must be preceded by its own delay decision; got %s" % kinds[:6])
